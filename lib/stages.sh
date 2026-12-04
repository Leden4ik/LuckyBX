#!/bin/bash
# Этапы установки. Каждый этап можно запускать повторно: он приводит систему к нужному виду.
# Что ставить, этапы читают из luckybx.conf (его заполняет мастер или файл ответов).

LBX_TPL="$LBX_CODE/templates"

stage_register system   "Система: пользователь, своп, DNS"
stage_register repos    "Репозитории пакетов"
stage_register nginx    "nginx"
stage_register php      "PHP"
stage_register database "База данных"
stage_register redis    "Redis"
stage_register push     "Push-сервер"
stage_register search   "Поиск OpenSearch"
stage_register sphinx   "Поиск Sphinx"
stage_register apache   "Apache за nginx"
stage_register mail     "Почта"
stage_register firewall "Файрвол"
stage_register protect  "Защита от подбора паролей (fail2ban)"
stage_register cli      "Команда luckybx"

# этап нужен при текущем выборе?
stage_wanted() {
	case "$1" in
		push)     [[ "$(conf_get LBX_PUSH y)" == y ]] ;;
		search)   [[ "$(conf_get LBX_SEARCH n)" == y ]] ;;
		sphinx)   [[ "$(conf_get LBX_SPHINX n)" == y ]] ;;
		apache)   [[ "$(conf_get LBX_APACHE n)" == y ]] ;;
		mail)     [[ "$(conf_get LBX_MAIL y)" == y ]] ;;
		firewall) [[ "$(conf_get LBX_FIREWALL y)" == y ]] ;;
		protect)  [[ "$(conf_get LBX_PROTECT y)" == y ]] ;;
		*) return 0 ;;
	esac
}

stage_system() {
	set -e
	pkg_update
	# EL поддерживает только последний минорный выпуск: пакеты в репозиториях собраны под него, а зависимости
	# указаны не везде (Node.js 22 на образе Alma 10.1 падал на старой c-ares). Поэтому сначала обновляем систему.
	if [[ $OS_FAMILY == el ]]; then
		dnf -y -q upgrade
		[[ "$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel 2>/dev/null | sort -V | tail -n 1)" == "$(uname -r)" ]] \
			|| warn_later "Обновилось ядро системы. Перезагрузите сервер, когда будет удобно."
	fi
	if [[ $OS_FAMILY == deb ]]; then
		pkg_install curl gnupg ca-certificates lsb-release unzip tar zstd rsync openssl "$(os_cron_pkg)"
	else
		pkg_install curl gnupg2 ca-certificates unzip tar zstd rsync openssl "$(os_cron_pkg)"
	fi
	# своп: без него на малой памяти ядро убивает базу под нагрузкой
	if [[ "$(conf_get LBX_SWAP y)" == y ]] && ! swapon --show --noheadings | grep -q .; then
		local sz=2; (($(mem_mb) > 6000)) && sz=4
		fallocate -l "${sz}G" /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
		grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
	fi
	# часовой пояс из мастера: PHP и база при установке возьмут его же
	local tz; tz=$(conf_get LBX_TZ)
	[[ -n "$tz" && "$tz" != "$(os_timezone)" ]] && timedatectl set-timezone "$tz"
	id "$BX_USER" >/dev/null 2>&1 || useradd -m -d "$BX_HOME" -s /bin/bash "$BX_USER"
	install -d -o "$BX_USER" -g "$BX_USER" -m 750 "$BX_HOME" "$BX_SITES_DIR"
	echo "d $LBX_RUN 0755 root root -" >/etc/tmpfiles.d/luckybx.conf
	systemd-tmpfiles --create /etc/tmpfiles.d/luckybx.conf
	install -d -m 755 /var/lib/luckybx/acme
	svc_on "$(os_cron_service)"
	# один DNS-сервер: разовый сбой роняет обновления Битрикса на полпути
	if (($(dns_count) < 2)); then dns_add_second; fi
}

# второй DNS-сервер туда, где его не перезапишут при перезагрузке
# Сколько настоящих DNS-серверов. У systemd-resolved (Ubuntu) в /etc/resolv.conf одна строка 127.0.0.53,
# это его посредник, а настоящие серверы в его собственном списке.
dns_resolved() { grep -q '^nameserver 127\.0\.0\.53' /etc/resolv.conf 2>/dev/null && [[ -f /run/systemd/resolve/resolv.conf ]]; }
dns_count() {
	if dns_resolved; then grep -c '^nameserver' /run/systemd/resolve/resolv.conf; else grep -c '^nameserver' /etc/resolv.conf; fi
}

dns_add_second() {
	local extra=8.8.8.8 con dev
	grep -qs "^nameserver $extra" /etc/resolv.conf /run/systemd/resolve/resolv.conf && extra=1.1.1.1
	if dns_resolved; then
		install -d -m 755 /etc/systemd/resolved.conf.d
		printf '# LuckyBX: второй DNS-сервер, чтобы обновления Битрикса не падали при сбое первого\n[Resolve]\nDNS=%s\n' "$extra" \
			>/etc/systemd/resolved.conf.d/luckybx.conf
		systemctl restart systemd-resolved && { echo "добавлен второй DNS-сервер $extra"; return 0; }
	elif [[ $OS_FAMILY == el ]] && command -v nmcli >/dev/null; then
		con=$(nmcli -t -f NAME,DEVICE con show --active | grep -v ':lo$' | head -1)
		dev=${con##*:}; con=${con%%:*}
		if [[ -n "$con" ]] && nmcli con mod "$con" +ipv4.dns "$extra" && nmcli dev reapply "$dev" >/dev/null; then
			echo "добавлен второй DNS-сервер $extra"; return 0
		fi
	elif [[ -f /etc/resolv.conf && ! -L /etc/resolv.conf ]] && ! command -v resolvconf >/dev/null; then
		# обычный файл, которым не управляет systemd-resolved или resolvconf
		cp -p /etc/resolv.conf /etc/resolv.conf.luckybx-orig
		echo "nameserver $extra" >>/etc/resolv.conf
		echo "добавлен второй DNS-сервер $extra"; return 0
	fi
	warn_later "В системе один DNS-сервер, а добавить второй сам я не смог: файлом /etc/resolv.conf управляет другая программа. При сбое этого сервера обновления Битрикса упадут на полпути. Добавьте второй в настройках сети."
}

stage_repos() {
	set -e
	local v
	if [[ $OS_FAMILY == deb ]]; then
		install -d -m 755 /etc/apt/keyrings
		curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor --yes -o /etc/apt/keyrings/nginx.gpg
		echo "deb [signed-by=/etc/apt/keyrings/nginx.gpg] https://nginx.org/packages/$OS_ID $OS_CODENAME nginx" >/etc/apt/sources.list.d/nginx.list
		if [[ $OS_ID == ubuntu ]]; then
			pkg_install software-properties-common
			add-apt-repository -y ppa:ondrej/php
		else
			curl -fsSL -o /etc/apt/keyrings/sury-php.gpg https://packages.sury.org/php/apt.gpg
			echo "deb [signed-by=/etc/apt/keyrings/sury-php.gpg] https://packages.sury.org/php/ $OS_CODENAME main" >/etc/apt/sources.list.d/php.list
		fi
		if [[ "$(db_engine)" == mariadb ]]; then
			curl -fsSL -o /etc/apt/keyrings/mariadb.pgp https://mariadb.org/mariadb_release_signing_key.pgp
			# deb.mariadb.org и rpm.mariadb.org отправляют на случайное зеркало, а часть зеркал недоступна
			# из России (киевское). dlm.mariadb.com раздаёт через CDN, его же берёт официальный скрипт MariaDB.
			echo "deb [signed-by=/etc/apt/keyrings/mariadb.pgp] https://dlm.mariadb.com/repo/mariadb-server/11.8/repo/$OS_ID $OS_CODENAME main" >/etc/apt/sources.list.d/mariadb.list
		else
			curl -fsSL -o /tmp/percona-release.deb https://repo.percona.com/apt/percona-release_latest.generic_all.deb
			pkg_install /tmp/percona-release.deb; rm -f /tmp/percona-release.deb
			percona-release setup -y ps-84-lts
		fi
		curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
		echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" >/etc/apt/sources.list.d/nodesource.list
	else
		v="${OS_VER%%.*}"
		pkg_install epel-release || pkg_install "https://dl.fedoraproject.org/pub/epel/epel-release-latest-$v.noarch.rpm"
		# сервер Remi временами не отвечает, с третьего раза обычно выходит
		local try
		for try in 1 2 3 4 5; do
			rpm -q remi-release >/dev/null 2>&1 && break
			((try == 1)) || sleep 15
			pkg_install "https://rpms.remirepo.net/enterprise/remi-release-$v.rpm" || ((try < 5))
		done
		cat >/etc/yum.repos.d/nginx.repo <<'EOF'
[nginx-stable]
name=nginx stable repo
baseurl=https://nginx.org/packages/centos/$releasever/$basearch/
gpgcheck=1
enabled=1
gpgkey=https://nginx.org/keys/nginx_signing.key
module_hotfixes=true
EOF
		if [[ "$(db_engine)" == mariadb ]]; then
			cat >/etc/yum.repos.d/mariadb.repo <<'EOF'
[mariadb]
name=MariaDB 11.8
baseurl=https://dlm.mariadb.com/repo/mariadb-server/11.8/yum/rhel/$releasever/$basearch
gpgkey=https://supplychain.mariadb.com/MariaDB-Server-GPG-KEY
gpgcheck=1
module_hotfixes=true
EOF
		else
			rpm -q percona-release >/dev/null 2>&1 || pkg_install https://repo.percona.com/yum/percona-release-latest.noarch.rpm
			percona-release setup -y ps-84-lts
		fi
		# на EL9 нужные версии Node.js и Redis лежат в модулях; на EL10 модулей нет, там Node.js 22 и Valkey в основном репозитории
		if ((v < 10)); then
			dnf -y -q module reset nodejs redis
			dnf -y -q module enable nodejs:22 redis:remi-7.2
		fi
	fi
	pkg_update
}

stage_nginx() {
	set -e
	pkg_install nginx
	# у сайтов каталоги 750, nginx читает их через группу
	usermod -aG "$BX_USER" nginx
	rm -f /etc/nginx/conf.d/default.conf
	if [[ ! -s "$LBX_SSL/default.crt" ]]; then
		openssl req -x509 -nodes -newkey rsa:2048 -days 3650 -subj "/CN=localhost" \
			-keyout "$LBX_SSL/default.key" -out "$LBX_SSL/default.crt" 2>/dev/null
		chmod 600 "$LBX_SSL/default.key"
	fi
	nginx_global_render
	nginx -t
	svc_on nginx
}

nginx_global_render() {
	# QUIC слушается с reuseport, а reuseport на одном адресе можно указать только один раз:
	# поэтому он здесь, у сервера по умолчанию, а сайты пишут просто «listen 443 quic»
	tpl_render "$LBX_TPL/nginx-global.conf" "SSL_DIR=$LBX_SSL" \
		"LISTEN_DEFAULT=$(net_listen "80 default_server")"$'\n'"$(net_listen "443 ssl default_server")"$'\n'"$(net_listen "443 quic reuseport default_server")" \
		>/etc/nginx/conf.d/00-luckybx.conf
}

# HTTP/3 идёт по UDP 443; у серверов, поставленных до него, в файрволе этого порта нет
fw_allow_quic() {
	local st
	if command -v firewall-cmd >/dev/null && systemctl is-active -q firewalld; then
		firewall-cmd -q --query-port=443/udp || { firewall-cmd -q --permanent --add-port=443/udp && firewall-cmd -q --reload; }
	elif command -v ufw >/dev/null; then
		st=$(ufw status 2>/dev/null)
		[[ "$st" == *"Status: active"* && "$st" != *"443/udp"* ]] && ufw allow 443/udp >/dev/null
	fi
	return 0
}

# php_setup ВЕРСИЯ: ставит версию PHP и кладёт наши настройки. Зовётся этапом и командой luckybx php add.
php_setup() {
	local v="$1" d
	tune_calc
	# берём только пакеты, которые есть в репозитории: у новых версий часть расширений
	# появляется позже, а OPcache в PHP 8.5 встроен в ядро и отдельным пакетом не нужен
	local p pk=() miss=()
	for p in $(php_pkgs "$v"); do
		if pkg_available "$p"; then pk+=("$p"); else miss+=("$p"); fi
	done
	[[ " ${pk[*]} " == *-fpm* ]] || { echo "PHP $v нет в репозитории"; return 1; }
	# без этих расширений сайт не откроется или потеряет кеш, поэтому такую версию не ставим вовсе
	for p in "${miss[@]}"; do
		[[ $p =~ -(redis|pecl-redis6|mbstring|mysql|mysqlnd|xml|gd|curl|zip|pecl-zip)$ ]] || continue
		warn_later "PHP $v не поставлен: в репозитории для вашей системы ещё нет пакета $p. Его обычно добавляют через несколько недель."
		return 1
	done
	pkg_install "${pk[@]}" || return 1
	((${#miss[@]})) && warn_later "Для PHP $v в репозитории пока нет пакетов: ${miss[*]}"
	for d in $(php_ini_dirs "$v"); do
		tpl_render "$LBX_TPL/php.ini" "TIMEZONE=$(os_timezone)" "OPCACHE=$(conf_get LBX_OPCACHE "$TUNE_OPCACHE")" \
			"INTERNED=$(conf_get LBX_INTERNED "$TUNE_INTERNED")" >"$d/90-luckybx.ini" || return 1
	done
	# пул из пакета не нужен, у каждого сайта свой. Без единого пула служба не стартует,
	# поэтому оставляем заглушку на сокете, к которому никто не обращается.
	d=$(php_pool_dir "$v")
	rm -f "$d/www.conf"
	cat >"$d/00-luckybx.conf" <<EOF
; LuckyBX: пул-заглушка, чтобы служба работала, пока нет сайтов на PHP $v
[luckybx-idle]
user = nobody
listen = $LBX_RUN/php$(php_id "$v")-idle.sock
pm = ondemand
pm.max_children = 1
EOF
	# по умолчанию при перезагрузке FPM обрывает текущие запросы (502 посреди обновления Битрикса,
	# импорта, обмена с 1С). Пусть ждёт их до минуты.
	d=$(php_fpm_conf "$v")
	if grep -q '^;\?process_control_timeout' "$d"; then
		sed -i 's|^;\?process_control_timeout.*|process_control_timeout = 60s|' "$d"
	else
		sed -i '/^\[global\]/a process_control_timeout = 60s' "$d"
	fi
	svc_on "$(php_service "$v")"
	phpext_secure_defaults "$v"
}

stage_php() {
	set -e
	php_setup "$(conf_get LBX_PHP 8.4)"
	"$(php_bin "$(conf_get LBX_PHP 8.4)")" -v | head -1
}

# настройки базы под Битрикс и под память сервера
db_render_conf() {
	tune_calc
	install -d -m 755 "$(db_confd)"
	if [[ "$(db_engine)" == percona ]]; then
		tpl_render "$LBX_TPL/percona.cnf" "INNODB=$(conf_get LBX_INNODB "$TUNE_INNODB")" "TEMPTABLE=$TUNE_TEMPTABLE" \
			"PFS=$( (($(mem_mb) < 4000)) && echo OFF || echo ON)" >"$(db_confd)/90-luckybx.cnf"
		# на EL основной my.cnf каталог с дополнительными настройками сам не подключает
		[[ $OS_FAMILY == el ]] && ! grep -q '^!includedir /etc/my.cnf.d' /etc/my.cnf 2>/dev/null && echo '!includedir /etc/my.cnf.d' >>/etc/my.cnf
	else
		tpl_render "$LBX_TPL/mariadb.cnf" "INNODB=$(conf_get LBX_INNODB "$TUNE_INNODB")" >"$(db_confd)/90-luckybx.cnf"
	fi
	return 0
}

# db_repo_check: пакет базы будет из её репозитория. Если репозиторий недоступен, apt молча берёт
# старую версию из самой ОС (на Ubuntu 24.04 MariaDB 10.11), а наши настройки рассчитаны на 11.8.
db_repo_check() {
	local pkg want cand
	if [[ "$(db_engine)" == percona ]]; then pkg=percona-server-server; want=8.4
	elif [[ $OS_FAMILY == deb ]]; then pkg=mariadb-server; want=11.8
	else pkg=MariaDB-server; want=11.8; fi
	if [[ $OS_FAMILY == deb ]]; then cand=$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/{print $2}')
	else
		# repoquery ищет имя без учёта регистра: на EL10 рядом с MariaDB-server приходит mariadb-server 10.11 из AppStream
		cand=$(dnf -q repoquery --latest-limit 1 --qf '%{name} %{version}\n' "$pkg" 2>/dev/null | awk -v p="$pkg" '$1==p{print $2}' | sort -V | tail -n 1)
	fi
	[[ "$cand" == *"$want"* ]] && return 0
	echo "$(db_title) недоступна: её репозиторий не отвечает, нашлась только версия «${cand:-никакая}»."
	echo "Проверьте доступ сервера в интернет и запустите install.sh --from repos"
	return 1
}

stage_database() {
	set -e
	db_repo_check
	# shellcheck disable=SC2046
	DEBIAN_FRONTEND=noninteractive pkg_install $(db_pkgs)
	db_render_conf
	svc_on "$(db_service)"
	# Percona на EL при первом запуске создаёт временный пароль root, который надо сменить.
	# Делаем вход root через сокет, как у MariaDB: пароль тогда не нужен вовсе.
	if ! db_cli -N -e 'SELECT 1' >/dev/null 2>&1 && [[ "$(db_engine)" == percona ]]; then
		local tmp pw
		tmp=$(grep 'temporary password' /var/log/mysqld.log 2>/dev/null | tail -n 1 | awk '{print $NF}')
		[[ -n "$tmp" ]] || { echo "не найден временный пароль root в /var/log/mysqld.log"; return 1; }
		# просроченный пароль сначала обязательно сменить, только потом что-то ещё
		pw="$(gen_password 16)Aa1!"
		mysql --connect-expired-password -uroot -p"$tmp" -e "ALTER USER 'root'@'localhost' IDENTIFIED BY '$pw';"
		mysql -uroot -p"$pw" -e "INSTALL PLUGIN auth_socket SONAME 'auth_socket.so';" 2>/dev/null || true
		mysql -uroot -p"$pw" -e "ALTER USER 'root'@'localhost' IDENTIFIED WITH auth_socket;"
		db_cli -N -e 'SELECT 1' >/dev/null
	fi
	# Percona на EL ставится с проверкой паролей, которая требует спецсимволы. Пароли баз мы генерируем
	# длинными и случайными, а спецсимволы ломают строку в dbconn.php. Оставляем только проверку длины.
	if [[ "$(db_engine)" == percona ]] && db_cli -N -e "SHOW VARIABLES LIKE 'validate_password.policy'" 2>/dev/null | grep -q .; then
		db_cli -e "SET PERSIST validate_password.policy = 'LOW'"
	fi
	db_cli -N -e "SELECT @@version, @@transaction_isolation, @@collation_server"
}

stage_redis() {
	set -e
	tune_calc
	local svc conf name cache
	svc=$(os_redis_service); conf=$(os_redis_conf); name=$(os_redis_name); cache=$(os_cache_conf)
	pkg_install "$(os_redis_pkg)"
	# основной: push-сервер и то, что нельзя терять, поэтому без вытеснения ключей
	if ! grep -q '^# LuckyBX' "$conf"; then
		cp -p "$conf" "$conf.luckybx-orig"
		cat >>"$conf" <<EOF

# LuckyBX
unixsocket $(os_redis_sock)
unixsocketperm 770
maxmemory 128mb
maxmemory-policy noeviction
EOF
	fi
	tpl_render "$LBX_TPL/redis-cache.conf" "MAXMEM=$(conf_get LBX_REDIS_CACHE "$TUNE_REDIS_CACHE")" "NAME=$name" >"$cache"
	chown "$name:$name" "$cache"; chmod 640 "$cache"
	tpl_render "$LBX_TPL/redis-cache.service" "NAME=$name" "CONF=$cache" >/etc/systemd/system/redis-cache.service
	usermod -aG "$name" "$BX_USER"
	systemctl daemon-reload
	svc_on "$svc" redis-cache
	sleep 1
	[[ -S "$(os_redis_sock)" && -S $OS_CACHE_SOCK ]]
}

# Публично вендор выкладывает только push-server 0.4.0, а в его библиотеках известные уязвимости: ws (отказ
# в обслуживании, утечка памяти), protobufjs и form-data (критичные) и др. До них можно достучаться из интернета:
# nginx пускает браузеры к push через /bitrix/sub/ и /bitrix/subws/. В 0.5.0 (пакет BitrixVM) вендор обновил те же
# библиотеки, код сервера не менялся. Делаем так же: свежие версии в тех же старших линейках, что у вендора.
# redis остаётся 3.x: в 4.x другой интерфейс. moment ставим явно, иначе ротатор журналов тянет старый.
push_deps_update() {
	local d=/opt/push-server/node_modules/push-server
	[[ -f "$d/server.js" ]] || return 1
	(cd "$d" && npm install --omit=dev --no-audit --no-fund \
		ws@8 protobufjs@8 superagent@10 winston@3 winston-daily-rotate-file@5 minimist@1 mysql@2 redis@3 moment@2)
}

stage_push() {
	set -e
	local tdir=/opt/push-server/node_modules/push-server/etc/push-server key t p f
	pkg_install nodejs
	command -v npm >/dev/null || pkg_install npm
	if [[ ! -f /opt/push-server/node_modules/push-server/server.js ]]; then
		# пакет вендора в репозиторий не кладём, качаем при установке
		install -d -m 755 /opt/push-server
		curl -fsSL -o /tmp/push-server.tgz "$(conf_get LBX_PUSH_URL https://repo.bitrix24.tech/vm/push-server-0.4.0.tgz)"
		# --prefix: иначе npm поднимается к чужому package.json выше по дереву и ставит туда
		npm install --prefix /opt/push-server --omit=dev /tmp/push-server.tgz
		rm -f /tmp/push-server.tgz
	fi
	push_deps_update || warn_later "Не удалось обновить библиотеки push-сервера (подробности в $LBX_LOG): он работает на прежних, в них есть известные уязвимости"
	install -d -m 750 -o root -g "$BX_USER" /etc/push-server
	install -d -o "$BX_USER" -g "$BX_USER" /var/log/push-server
	key=$(conf_get LBX_PUSH_KEY)
	[[ -n "$key" ]] || { key=$(gen_password 64); conf_set LBX_PUSH_KEY "$key"; }
	for t in sub:8010 pub:9010; do
		p=${t#*:}; t=${t%%:*}; f=/etc/push-server/push-server-$t-$p.json
		sed -e "s|__PORT__|$p|g; s|__WS_HOST__|127.0.0.1|; s|__SUBWSPATH__|/bitrix/subws/|; s|__PUBPATH__|/bitrix/pub/|; s|__RESTPATH__|/bitrix/rest/|" \
			-e "s|__REDIS_SOCK__|$(os_redis_sock)|; s|__SECURITY_KEY__|$key|; s|__IP_LIST__|\"127.0.0.1\"|" \
			"$tdir/push-server-$t-__PORT__.json" >"$f"
		chown root:"$BX_USER" "$f"; chmod 640 "$f"
	done
	tpl_render "$LBX_TPL/push-server@.service" "REDIS_SERVICE=$(os_redis_service)" >/etc/systemd/system/push-server@.service
	systemctl daemon-reload
	svc_on push-server@sub-8010 push-server@pub-9010
	install -m 644 "$LBX_TPL/nginx-push.conf" /etc/nginx/conf.d/01-luckybx-push.conf
	nginx -t && systemctl reload nginx
	sleep 3
	curl -fsS -m 5 -o /dev/null http://127.0.0.1:9010/server-stat/
	# по этому ключу сайты получают адреса push в nginx; с --unattended его никто больше не запишет
	conf_set LBX_PUSH y
	# сайты, созданные до push (или с прежней ошибкой, когда ключа не было), получают адреса сейчас
	if [[ -n "$(site_list)" ]]; then sites_rebuild_nginx; fi
}

stage_mail() {
	set -e
	if [[ $OS_FAMILY == deb ]]; then
		echo "postfix postfix/main_mailer_type select Internet Site" | debconf-set-selections
		echo "postfix postfix/mailname string $(hostname -f)" | debconf-set-selections
	fi
	pkg_install postfix
	# только отправка с самого сервера, снаружи порт 25 не слушаем
	postconf -e inet_interfaces=loopback-only inet_protocols=ipv4 mydestination=localhost
	svc_on postfix
	mail_local_dest
	# поиск по содержимому документов; catdoc есть не во всех репозиториях
	pkg_install poppler-utils || true
	if pkg_available catdoc; then pkg_install catdoc
	elif ! catdoc_build >>"$LBX_LOG" 2>&1; then
		warn_later "catdoc не собрался (подробности в $LBX_LOG): поиск по содержимому старых файлов doc, xls и ppt работать не будет. Файлы docx, xlsx и pdf ищутся."
	fi
}

# catdoc (catdoc, xls2csv, catppt) нужен поиску Битрикса для старых doc, xls и ppt. В Alma и Rocky, в том числе
# в EPEL 9 и 10, его нет. Собираем из исходников Debian: та же версия 0.95 с их правками, включая исправления уязвимостей.
# Суммы закреплены; если Debian уберёт эти файлы из пула, адрес можно сменить в LBX_CATDOC_URL.
catdoc_build() {
	local d url p rc
	command -v catdoc >/dev/null && return 0
	url=$(conf_get LBX_CATDOC_URL https://deb.debian.org/debian/pool/main/c/catdoc)
	pkg_install gcc make patch xz || return 1
	d=$(mktemp -d)
	curl -fsSL -o "$d/src.tar.gz" "$url/catdoc_0.95.orig.tar.gz" && curl -fsSL -o "$d/deb.tar.xz" "$url/catdoc_0.95-6.debian.tar.xz" \
		|| { rm -rf "$d"; return 1; }
	printf '%s  %s\n' 0d6ef66ff18d93915e62d77845194ba92bf49b60305c51f866a6f55421e37a79 "$d/src.tar.gz" \
		943ec46b792d576c469212a75e4d702c672b664558176440f76ccbc03510dc70 "$d/deb.tar.xz" | sha256sum -c --quiet || { rm -rf "$d"; return 1; }
	(
		set -e
		cd "$d"
		tar xzf src.tar.gz --no-same-owner
		cd catdoc-0.95
		tar xJf ../deb.tar.xz --no-same-owner
		for p in $(grep -v '^#' debian/patches/series); do patch -p1 -s <"debian/patches/$p"; done
		./configure --prefix=/usr/local --disable-wordview
		make
		make install
	)
	rc=$?
	rm -rf "$d"
	((rc == 0)) && command -v catdoc >/dev/null
}

stage_firewall() {
	set -e
	local ssh; ssh=$(os_ssh_port)
	if [[ $OS_FAMILY == el ]]; then
		pkg_install firewalld
		systemctl enable -q --now firewalld
		firewall-cmd -q --permanent --add-port="$ssh/tcp"
		# службы и порты отдельными командами: firewall-cmd не даёт смешивать --add-service и --add-port
		firewall-cmd -q --permanent --add-service=http --add-service=https
		firewall-cmd -q --permanent --add-port=443/udp
		firewall-cmd -q --permanent --remove-service=cockpit 2>/dev/null || true
		firewall-cmd -q --reload
		firewall-cmd --list-all | grep -E 'services|ports'
	else
		pkg_install ufw
		# сначала правило для SSH, потом включение: иначе можно остаться без доступа
		ufw allow "$ssh/tcp" >/dev/null
		ufw allow 80/tcp >/dev/null
		ufw allow 443/tcp >/dev/null
		ufw allow 443/udp >/dev/null
		# пока ufw выключен, «ufw status» правил не показывает; добавленные видны в «ufw show added»
		ufw show added | grep -q "allow $ssh/tcp" || { echo "правило для SSH не добавилось, файрвол не включаю"; return 1; }
		ufw --force enable
		ufw status
	fi
}

stage_cli() {
	set -e
	# код живёт в /opt/luckybx, команда luckybx указывает туда
	if [[ "$(readlink -f "$LBX_CODE")" != "$(readlink -f "$LBX_OPT")" ]]; then
		install -d -m 755 "$LBX_OPT"
		cp -a "$LBX_CODE/." "$LBX_OPT/"
	fi
	chmod 755 "$LBX_OPT/luckybx" "$LBX_OPT/install.sh"
	ln -sfn "$LBX_OPT/luckybx" /usr/local/bin/luckybx
	LBX_TPL="$LBX_OPT/templates" tune_unit_install
	maint_units_install
	# новая версия Sphinx из нового LuckyBX; если сайт Sphinx не ответил, работает прежняя
	offsite_upgrade || warn_later "Новая версия программы для копий не поставилась, работает прежняя"
	sphinx_upgrade || warn_later "Новая версия Sphinx не поставилась, работает прежняя. Повторить: /opt/luckybx/install.sh --only sphinx --unattended"
	# панель и меню при входе root в терминал, если их не выключили
	if [[ "$(conf_get LBX_LOGIN_MENU y)" == y ]]; then login_menu on >/dev/null; fi
	# после обновления кода конфиги nginx собираются заново из новых шаблонов
	if [[ -f /etc/nginx/conf.d/00-luckybx.conf ]]; then
		LBX_TPL="$LBX_OPT/templates"
		nginx_global_render
		fw_allow_quic
		sites_rebuild_nginx
		# пулы PHP тоже из новых шаблонов; FPM дождётся текущих запросов
		local d v
		for d in $(site_list); do site_render_pool "$d"; site_cron_refresh "$d"; done
		# при перезагрузке FPM оставляет открытый сокет со старыми правами; если права сменились, нужен перезапуск
		local need
		for v in $(php_versions_installed); do
			need=reload
			for d in $(site_list); do
				[[ "$(site_get "$d" PHP)" == "$v" && -S "$LBX_RUN/site-$(site_id "$d").sock" ]] || continue
				[[ "$(stat -c %U "$LBX_RUN/site-$(site_id "$d").sock")" == "$BX_USER" ]] || need=restart
			done
			systemctl "$need" "$(php_service "$v")"
		done
		if apache_installed; then
			apache_render_global
			for d in $(apache_sites); do apache_render_site "$d"; done
			# Apache может стоять выключенным (comp apache off)
			if systemctl is-active -q "$(apache_service)"; then systemctl reload "$(apache_service)"; fi
		fi
	fi
	return 0
}
