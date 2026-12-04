#!/bin/bash
# Различия между семействами ОС собраны здесь: пакеты, пути, имена служб.
# Остальной код спрашивает у этих функций и про ОС не знает.

OS_FAMILY=""   # deb | el
OS_ID=""; OS_VER=""; OS_CODENAME=""; OS_NAME=""

os_detect() {
	[[ -r /etc/os-release ]] || return 1
	# shellcheck disable=SC1091
	. /etc/os-release
	OS_ID="${ID:-}"; OS_VER="${VERSION_ID:-}"; OS_CODENAME="${VERSION_CODENAME:-}"; OS_NAME="${PRETTY_NAME:-$OS_ID}"
	case "$OS_ID" in
		debian|ubuntu) OS_FAMILY=deb ;;
		almalinux|rocky|centos|ol|rhel) OS_FAMILY=el ;;
		*) return 1 ;;
	esac
}

# os_supported: 0 проверено, 2 должно работать, но не проверял, 1 не поддерживается
os_supported() {
	case "$OS_ID:${OS_VER%%.*}" in
		debian:12|debian:13|ubuntu:22|ubuntu:24|almalinux:9|almalinux:10|rocky:9|centos:10) return 0 ;;
		centos:9|ol:9|rhel:9|rocky:10|ol:10|rhel:10) return 2 ;;
		*) return 1 ;;
	esac
}

pkg_update() {
	if [[ $OS_FAMILY == deb ]]; then pkg_wait_auto; DEBIAN_FRONTEND=noninteractive apt-get update -q -o DPkg::Lock::Timeout=1200; else dnf -y -q makecache; fi
}
pkg_install() {
	if [[ $OS_FAMILY == deb ]]; then
		pkg_wait_auto
		DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o DPkg::Lock::Timeout=1200 "$@"
	else
		dnf -y -q install "$@"
	fi
}
pkg_available() {
	if [[ $OS_FAMILY == deb ]]; then apt-cache show "$1" >/dev/null 2>&1; else dnf -q info "$1" >/dev/null 2>&1; fi
}
# Свежий Debian и Ubuntu после загрузки сами ставят обновления (unattended-upgrades) и держат dpkg.
# На старом образе хостера это 150 пакетов с ядром по одному, полчаса. Прерывать не стану: ждём, пока
# процесс жив (до часа), а там apt ещё сам подождёт освобождения dpkg.
pkg_auto_running() { pgrep -f /usr/bin/unattended-upgrade >/dev/null 2>&1; }
pkg_wait_auto() {
	local i
	for ((i = 0; i < 360; i++)); do pkg_auto_running || return 0; sleep 10; done
	return 0
}
pkg_busy_note() {
	[[ $OS_FAMILY == deb ]] && pkg_auto_running || return 0
	ui_info "Система сейчас сама ставит обновления (unattended-upgrades). Продолжу, как только она закончит: на свежем сервере это бывает до получаса."
}
svc_on() { systemctl enable -q "$@" && systemctl restart "$@"; }

# SELinux в режиме enforcing пока не поддерживаю: метки под раскладку LuckyBX не ставятся, nginx и PHP
# не прочитают сайты. Перевожу в permissive: правила не применяются, но метки и журнал остаются,
# так что вернуть enforcing потом можно без переразметки.
os_selinux_enforcing() { command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" == Enforcing ]]; }
os_selinux_check() { # os_selinux_check БЕЗ_ВОПРОСОВ ТОЛЬКО_ПЛАН
	os_selinux_enforcing || return 0
	ui_warn "SELinux включён (enforcing). С ним LuckyBX пока не работает: nginx и PHP не получат доступа к сайтам. Нужен мягкий режим (permissive): запреты не действуют, только пишутся в журнал."
	(($2)) && return 0
	if (($1)); then
		[[ "$(conf_get LBX_SELINUX)" == permissive ]] \
			|| die "Остановился, ничего не меняя. Переведите SELinux в permissive сами или добавьте в файл ответов строку LBX_SELINUX=permissive"
	else
		ui_confirm "Перевести SELinux в permissive сейчас и после перезагрузки?" y \
			|| die "Остановился, ничего не меняя. Без permissive установка не пройдёт."
	fi
	setenforce 0 || die "Не удалось переключить SELinux (setenforce 0)"
	[[ -f /etc/selinux/config ]] && sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
	log "SELinux переведён в permissive"
	ui_success "SELinux переведён в permissive"
}

# --- имена, которые отличаются -------------------------------------------------
# EL10 вместо Redis даёт Valkey: тот же протокол и настройки, другие имена пакета, службы, пользователя и путей
os_valkey()        { [[ $OS_FAMILY == el ]] && ((${OS_VER%%.*} >= 10)); }
os_redis_name()    { os_valkey && echo valkey || echo redis; }
os_redis_pkg()     { if [[ $OS_FAMILY == deb ]]; then echo redis-server; else os_redis_name; fi; }
os_redis_service() { if [[ $OS_FAMILY == deb ]]; then echo redis-server; else os_redis_name; fi; }
os_redis_etc()     { echo "/etc/$(os_redis_name)"; }
os_redis_conf()    { echo "$(os_redis_etc)/$(os_redis_name).conf"; }
os_redis_sock()    { echo "/run/$(os_redis_name)/$(os_redis_name).sock"; }
os_redis_cli()     { "$(os_redis_name)-cli" "$@"; }
# второй экземпляр под кеш сайтов, путь сокета у него свой и одинаковый везде
os_cache_conf()    { echo "$(os_redis_etc)/redis-cache.conf"; }
OS_CACHE_SOCK=/run/redis-cache/redis.sock
os_cron_service()  { [[ $OS_FAMILY == deb ]] && echo cron || echo crond; }
os_cron_pkg()      { [[ $OS_FAMILY == deb ]] && echo cron || echo cronie; }
# --- база: MariaDB 11.8 или Percona Server 8.4. Выбирается при установке и потом не меняется ---
db_engine()  { conf_get LBX_DB mariadb; }
db_title()   { [[ "$(db_engine)" == percona ]] && echo "Percona Server 8.4" || echo "MariaDB 11.8"; }
db_service() {
	if [[ "$(db_engine)" == percona ]]; then [[ $OS_FAMILY == deb ]] && echo mysql || echo mysqld; else echo mariadb; fi
}
db_confd() {
	if [[ "$(db_engine)" == percona ]]; then [[ $OS_FAMILY == deb ]] && echo /etc/mysql/mysql.conf.d || echo /etc/my.cnf.d
	else [[ $OS_FAMILY == deb ]] && echo /etc/mysql/mariadb.conf.d || echo /etc/my.cnf.d; fi
}
db_pkgs() {
	if [[ "$(db_engine)" == percona ]]; then echo "percona-server-server percona-server-client"
	else [[ $OS_FAMILY == deb ]] && echo "mariadb-server mariadb-client" || echo "MariaDB-server MariaDB-client"; fi
}
# клиент и дамп: у MariaDB свои имена команд, у Percona — mysql и mysqldump
db_cli()  { if [[ "$(db_engine)" == percona ]]; then mysql "$@"; else mariadb "$@"; fi; }
db_dump() { if [[ "$(db_engine)" == percona ]]; then mysqldump --set-gtid-purged=OFF "$@"; else mariadb-dump "$@"; fi; }
# db_dump_db БАЗА [ключи дампа]: дамп базы сайта без временных копий таблиц site_checker_*.
# Их создаёт и тут же удаляет «Проверка системы» Битрикса (и наше исправление структуры); если дамп
# попадёт на такую таблицу, он падает с «Table ... doesn't exist». Поэтому таблицы перечисляем сами.
db_dump_db() {
	local db="$1" t; shift
	local tables=()
	while IFS= read -r t; do [[ -n "$t" ]] && tables+=("$t"); done < <(db_cli -N -e "SELECT TABLE_NAME FROM information_schema.TABLES
		WHERE TABLE_SCHEMA='$db' AND TABLE_NAME NOT LIKE 'site\\_checker\\_%' ORDER BY TABLE_NAME")
	((${#tables[@]})) || { db_dump "$@" "$db"; return; }
	db_dump "$@" "$db" "${tables[@]}"
}

# --- PHP: несколько версий рядом ----------------------------------------------
# Debian/Ubuntu (Sury): php8.4-fpm, /etc/php/8.4, служба php8.4-fpm, /usr/bin/php8.4
# EL (Remi, отдельные наборы): php84-php-fpm, /etc/opt/remi/php84, служба php84-php-fpm, /usr/bin/php84
php_id()       { echo "${1//./}"; }   # 8.4 -> 84
php_service()  { [[ $OS_FAMILY == deb ]] && echo "php$1-fpm" || echo "php$(php_id "$1")-php-fpm"; }
php_bin()      { [[ $OS_FAMILY == deb ]] && echo "/usr/bin/php$1" || echo "/usr/bin/php$(php_id "$1")"; }
php_fpm_conf() { [[ $OS_FAMILY == deb ]] && echo "/etc/php/$1/fpm/php-fpm.conf" || echo "/etc/opt/remi/php$(php_id "$1")/php-fpm.conf"; }
php_pool_dir() { [[ $OS_FAMILY == deb ]] && echo "/etc/php/$1/fpm/pool.d" || echo "/etc/opt/remi/php$(php_id "$1")/php-fpm.d"; }
# каталоги, куда положить свой ini, чтобы он действовал и в FPM, и в командной строке
php_ini_dirs() {
	if [[ $OS_FAMILY == deb ]]; then echo "/etc/php/$1/fpm/conf.d /etc/php/$1/cli/conf.d"; else echo "/etc/opt/remi/php$(php_id "$1")/php.d"; fi
}
php_ver_ge() { [[ "$(printf '%s
%s
' "$2" "$1" | sort -V | head -n1)" == "$2" ]]; }   # $1 >= $2
php_pkgs() {
	local v="$1" p e out=""
	if [[ $OS_FAMILY == deb ]]; then
		p="php$v"
		for e in fpm cli common gd mbstring mysql opcache xml zip curl intl ldap bcmath soap apcu redis igbinary msgpack; do
			# с PHP 8.5 OPcache встроен в ядро, отдельного пакета нет
			[[ $e == opcache ]] && php_ver_ge "$v" 8.5 && continue
			out+=" $p-$e"
		done
	else
		p="php$(php_id "$v")-php"
		for e in fpm cli gd mbstring mysqlnd opcache xml intl ldap bcmath soap process sodium pecl-zip pecl-apcu pecl-redis6 pecl-igbinary pecl-msgpack; do
			[[ $e == opcache ]] && php_ver_ge "$v" 8.5 && continue
			out+=" $p-$e"
		done
	fi
	echo "$out"
}
# php_ready ВЕРСИЯ: есть ли в репозитории всё, без чего Битрикс не работает. Для Ubuntu расширения к новой
# версии собирают позже самой PHP: у 8.6 в декабре 2026 не было redis. Вопрос задаётся и до подключения
# репозитория, поэтому смотрим список пакетов в сети. Нет ответа, значит версию не предлагаем.
declare -A PHP_READY=()
php_ready() {
	local v="$1" list
	[[ $OS_ID == ubuntu ]] && php_ver_ge "$v" 8.6 || return 0
	php_installed "$v" && return 0
	if [[ -z "${PHP_READY[$v]:-}" ]]; then
		list=$(curl -fsSL -m 20 "https://ppa.launchpadcontent.net/ondrej/php/ubuntu/dists/$OS_CODENAME/main/binary-$(dpkg --print-architecture)/Packages.gz" 2>/dev/null | gunzip -c 2>/dev/null | grep -E '^Package: ')
		if grep -qx "Package: php$v-redis" <<<"$list"; then PHP_READY[$v]=y; else PHP_READY[$v]=n; fi
	fi
	[[ ${PHP_READY[$v]} == y ]]
}
php_installed() { [[ -x "$(php_bin "$1")" ]]; }
php_versions_installed() { local v; for v in 8.2 8.3 8.4 8.5 8.6; do php_installed "$v" && echo "$v"; done; }

# порт SSH, чтобы файрвол не закрыл доступ
os_ssh_port() {
	local p; p=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}')
	echo "${p:-22}"
}
os_timezone() { timedatectl show -p Timezone --value 2>/dev/null || echo UTC; }
