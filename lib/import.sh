#!/bin/bash
# Перенос сайта на Битриксе с другого сервера (BitrixVM, обычный хостинг, другой LuckyBX) или из снятой копии.
#   luckybx site import ДОМЕН --from root@старый-сервер [--port 22] [--path КАТАЛОГ] [--old-domain ИМЯ] [--php 8.4]
#   luckybx site import ДОМЕН --from /каталог/с/файлами --dump база.sql[.gz|.zst] [--old-domain ИМЯ]
# Старый сервер только читается: файлы забираются rsync (или tar), база дампом по SSH.

imp_ssh() { ssh -o ControlMaster=auto -o ControlPath="$LBX_RUN/ssh/%C" -o ControlPersist=15m \
	-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -p "$IMP_PORT" "$@"; }

# imp_remote_root ДОМЕН: где лежит сайт на старом сервере, если путь не указали
imp_remote_root() {
	local d="$1" p
	# LuckyBX: /home/bitrix/sites/ДОМЕН/www. BitrixVM: основной сайт в /home/bitrix/www, остальные в /home/bitrix/ext_www/ДОМЕН;
	# хостинги обычно кладут в каталог с именем домена
	for p in "/home/bitrix/sites/$d/www" "/home/bitrix/ext_www/$d" /home/bitrix/www "/var/www/$d" "/var/www/$d/public_html" "/var/www/html"; do
		imp_ssh "$IMP_FROM" "test -f '$p/bitrix/.settings.php'" 2>/dev/null && { echo "$p"; return 0; }
	done
	return 1
}

# параметры подключения к базе из перенесённого .settings.php (запасной вариант — dbconn.php)
imp_db_params() {
	local www="$1"
	"$(php_bin "$2")" -r '
		$s = @include $argv[1] . "/bitrix/.settings.php";
		$c = is_array($s) ? ($s["connections"]["value"]["default"] ?? []) : [];
		if (empty($c["database"]) && is_file($argv[1] . "/bitrix/php_interface/dbconn.php")) {
			$t = file_get_contents($argv[1] . "/bitrix/php_interface/dbconn.php");
			foreach (["host" => "DBHost", "database" => "DBName", "login" => "DBLogin", "password" => "DBPassword"] as $k => $v) {
				if (preg_match("/\\\$" . $v . "\s*=\s*([\"\x27])(.*?)\\1/", $t, $m)) { $c[$k] = stripcslashes($m[2]); }
			}
		}
		foreach (["host", "database", "login", "password"] as $k) { echo base64_encode((string)($c[$k] ?? "")), "\n"; }
	' "$www"
}

site_import() {
	local d="${1:-}" from="" path="" dump="" old="" php args=() www base db src_db src_host src_user src_pass out e ex=()
	shift || true
	php=$(conf_get LBX_PHP 8.4)
	IMP_PORT=22
	while (($#)); do
		case "$1" in
			--from) from="$2"; shift 2 ;;
			--port) IMP_PORT="$2"; shift 2 ;;
			--path) path="${2%/}"; shift 2 ;;
			--dump) dump="$2"; shift 2 ;;
			--old-domain) old="${2,,}"; shift 2 ;;
			--php) php="$2"; shift 2 ;;
			*) ui_error "Непонятный параметр: $1"; return 1 ;;
		esac
	done
	d="${d,,}"; old="${old:-$d}"
	[[ -n "$d" && -n "$from" ]] || { ui_error "Нужно: luckybx site import ДОМЕН --from root@сервер | --from КАТАЛОГ --dump ФАЙЛ"; return 1; }
	site_valid_domain "$d" || { ui_error "«$d» не похоже на доменное имя"; return 1; }
	site_exists "$d" && { ui_error "Сайт $d уже есть. Перенос делается в новый сайт."; return 1; }
	[[ "$IMP_PORT" =~ ^[0-9]+$ ]] || { ui_error "Порт SSH числом"; return 1; }
	php_installed "$php" || { ui_error "PHP $php не установлен. Поставить: luckybx php add $php"; return 1; }

	local remote=y
	if [[ "$from" == /* ]]; then
		remote=n; path="${from%/}"
		[[ -f "$path/bitrix/.settings.php" ]] || { ui_error "В $path нет bitrix/.settings.php: это не корень сайта на Битриксе"; return 1; }
		[[ -f "$dump" ]] || { ui_error "Для переноса из каталога нужен дамп базы: --dump ФАЙЛ"; return 1; }
	else
		IMP_FROM="$from"
		# только свой подкаталог: общий /run/luckybx с сокетами PHP должен оставаться открытым для nginx
		install -d -m 700 "$LBX_RUN/ssh"
		ui_step "Подключаюсь к $from (если спросит пароль, он нужен один раз)"
		imp_ssh "$IMP_FROM" true || { ui_error "Не удалось зайти на $from по SSH"; return 1; }
		if [[ -z "$path" ]]; then
			path=$(imp_remote_root "$old") || { ui_error "Не нашёл сайт на $from. Укажите каталог: --path /путь/к/корню/сайта"; return 1; }
		fi
		imp_ssh "$IMP_FROM" "test -f '$path/bitrix/.settings.php'" || { ui_error "На $from в $path нет bitrix/.settings.php"; return 1; }
		# связанный сайт (ядро ссылкой на другой сайт) переносится после основного: site add --link
		if imp_ssh "$IMP_FROM" "test -L '$path/bitrix'"; then
			ui_error "В $path ядро Битрикса ссылкой на другой сайт ($(imp_ssh "$IMP_FROM" "readlink '$path/bitrix'")). Перенесите основной сайт, а этот создайте как связанный: luckybx site add $d --link ОСНОВНОЙ"
			return 1
		fi
		# подключение к базе читаем до копирования: заодно узнаём размер базы
		local tmpd; tmpd=$(mktemp -d); install -d "$tmpd/bitrix/php_interface"
		imp_ssh "$IMP_FROM" "cat '$path/bitrix/.settings.php'" >"$tmpd/bitrix/.settings.php"
		imp_ssh "$IMP_FROM" "cat '$path/bitrix/php_interface/dbconn.php' 2>/dev/null" >"$tmpd/bitrix/php_interface/dbconn.php"
		mapfile -t args < <(imp_db_params "$tmpd" "$php"); rm -rf "$tmpd"
		src_host=$(base64 -d <<<"${args[0]:-}"); src_db=$(base64 -d <<<"${args[1]:-}")
		src_user=$(base64 -d <<<"${args[2]:-}"); src_pass=$(base64 -d <<<"${args[3]:-}")
		[[ -n "$src_db" && -n "$src_user" ]] || { ui_error "Не прочитал подключение к базе из bitrix/.settings.php на $from"; return 1; }
		# место: файлы без кеша плюс база (по каталогу базы на диске, если он там же) с запасом в гигабайт
		local fk dk free
		fk=$(imp_ssh "$IMP_FROM" "du -sk --exclude=cache --exclude=managed_cache --exclude=stack_cache --exclude=resize_cache --exclude=backup '$path' 2>/dev/null | cut -f1")
		dk=$(imp_ssh "$IMP_FROM" "du -sk '/var/lib/mysql/$src_db' 2>/dev/null | cut -f1")
		free=$(df -Pk "$BX_SITES_DIR" | awk 'NR==2{print $4}')
		ui_info "Сайт на старом сервере: $path, файлы $((${fk:-0} / 1024)) МБ, база $([[ -n "$dk" ]] && echo "$((dk / 1024)) МБ" || echo "неизвестного размера") ($src_db), свободно здесь $((free / 1024)) МБ"
		if (( ${fk:-0} + ${dk:-0} + 1048576 > free )); then
			ui_error "Места на диске не хватит: нужно примерно $(( (${fk:-0} + ${dk:-0}) / 1024 + 1024 )) МБ"; return 1
		fi
	fi
	if [[ "${LBX_YES:-0}" != 1 ]]; then
		ui_confirm "Перенести $([[ $remote == y ]] && echo "$from:$path" || echo "$path") в новый сайт $d (PHP $php)? Старый сервер не меняется." y || { ui_cancel; return; }
	fi

	site_add "$d" --php "$php" >/dev/null || { ui_error "Не удалось создать сайт $d"; return 1; }
	base=$(site_base "$d"); www="$base/www"; db=$(site_get "$d" DB_NAME)
	local fail="Перенос не закончен. Сайт $d можно убрать: luckybx site del $d, и повторить."

	# --- файлы ---
	ui_step "Перенос $d: файлы"
	for e in "${BACKUP_EXCLUDES[@]}"; do ex+=(--exclude="${e#.}"); done
	if [[ $remote == y ]]; then
		if imp_ssh "$IMP_FROM" "command -v rsync" >/dev/null 2>&1 && command -v rsync >/dev/null; then
			rsync -a --delete --info=progress2 -e "ssh -o ControlPath=$LBX_RUN/ssh/%C -p $IMP_PORT" "${ex[@]}" "$IMP_FROM:$path/" "$www/" \
				|| { ui_error "rsync не закончил копирование. $fail"; return 1; }
		else
			# на хостинге без rsync: tar через SSH
			local tex=() ; for e in "${BACKUP_EXCLUDES[@]}"; do tex+=("--exclude='$e'"); done
			imp_ssh "$IMP_FROM" "cd '$path' && tar ${tex[*]} -cf - ." | tar -C "$www" -xf - \
				|| { ui_error "Копирование файлов через tar не удалось. $fail"; return 1; }
		fi
	else
		if command -v rsync >/dev/null; then
			rsync -a --delete "${ex[@]}" "$path/" "$www/" || { ui_error "Копирование файлов не удалось. $fail"; return 1; }
		else
			local tex=(); for e in "${BACKUP_EXCLUDES[@]}"; do tex+=(--exclude="$e"); done
			tar -C "$path" "${tex[@]}" -cf - . | tar -C "$www" -xf - || { ui_error "Копирование файлов не удалось. $fail"; return 1; }
		fi
	fi
	chown -R "$BX_USER:$BX_USER" "$www"
	# каталоги кеша исключены, но должны существовать
	runuser -u "$BX_USER" -- install -d "$www/bitrix/cache" "$www/bitrix/managed_cache" "$www/bitrix/stack_cache" "$www/upload/tmp"

	# --- база ---
	ui_step "Перенос $d: база"
	if [[ $remote == y ]]; then
		# у MariaDB свой mariadb-dump, у MySQL и Percona mysqldump; mysqldump 8 без этих ключей пишет в дамп GTID и требует лишних прав
		local dbin dflags="--single-transaction --quick --routines --triggers --default-character-set=utf8mb4 --no-tablespaces"
		dbin=$(imp_ssh "$IMP_FROM" "command -v mariadb-dump || command -v mysqldump")
		[[ -n "$dbin" ]] || { ui_error "На $from нет ни mariadb-dump, ни mysqldump. $fail"; return 1; }
		imp_ssh "$IMP_FROM" "$dbin --help 2>/dev/null | grep -q set-gtid-purged" && dflags+=" --set-gtid-purged=OFF"
		# пароль идёт на старый сервер через ввод, а не в командной строке
		local h="${src_host%%:*}" sock=""
		[[ "$src_host" == *:/* ]] && sock="${src_host#*:}"
		# в my.cnf внутри кавычек экранируются обратная косая и кавычка
		local qu qp bs='\' q='"'
		qu=${src_user//$bs/$bs$bs}; qu=${qu//$q/$bs$q}; qp=${src_pass//$bs/$bs$bs}; qp=${qp//$q/$bs$q}
		printf '[client]\nuser="%s"\npassword="%s"\n%s\n' "$qu" "$qp" \
			"$([[ -n $sock ]] && echo "socket=$sock" || echo "host=${h:-localhost}")" \
			| imp_ssh "$IMP_FROM" "$dbin --defaults-extra-file=/dev/stdin $dflags '$src_db' | gzip -1" \
			| gunzip | imp_sql_filter check | db_cli "$db"
		local ps=("${PIPESTATUS[@]}")
		[[ ${ps[1]} -eq 0 && ${ps[2]} -eq 0 && ${ps[3]} -eq 0 && ${ps[4]} -eq 0 ]] || { ui_error "Дамп или загрузка базы не удались (коды ${ps[*]}). $fail"; return 1; }
	else
		case "$dump" in
			*.zst) zstd -dc "$dump" ;;
			*.gz) gunzip -c "$dump" ;;
			*) cat "$dump" ;;
		esac | imp_sql_filter | db_cli "$db"
		local ps=("${PIPESTATUS[@]}")
		[[ ${ps[0]} -eq 0 && ${ps[2]} -eq 0 ]] || { ui_error "Загрузка базы из $dump не удалась. $fail"; return 1; }
	fi
	ui_info "Таблиц в базе: $(db_cli -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$db'")"

	# --- настройки ---
	ui_step "Перенос $d: подключение к новой базе, кеш, push, следы старого сервера"
	out=$(runuser -u "$BX_USER" -- env BXROOT="$www" BXDOMAIN="$d" BXOLDDOMAIN="$old" BXIMPORT=y \
		BXDB="$db" BXDBUSER="$(site_get "$d" DB_USER)" BXDBPASS="$(site_get "$d" DB_PASS)" \
		"$(php_bin "$php")" "$LBX_CODE/tools/bxtool.php" clone-fix 2>&1)
	if [[ "$(tail -n 1 <<<"$out")" != ok ]]; then
		log "перенос $d: clone-fix: $out"; event site.import "$d" fail "перенос $d: перенастройка не прошла"; ui_error "Перенастройка сайта не прошла:"; sed 's/<[^>]*>//g' <<<"$out" | tail -n 5 >&2
		ui_info "$fail"; return 1
	fi
	sed '$d' <<<"$out"
	[[ -f /etc/push-server/push-server-sub-8010.json ]] || comp_bx_sites_one "$d" pull-off
	conf_set FINISHED "$(date +%F)" "$(site_conf "$d")"
	conf_set IMPORTED "$([[ $remote == y ]] && echo "$from:$path" || echo "$path")" "$(site_conf "$d")"
	site_finish "$d" >/dev/null || ui_warn "site finish для $d не прошёл, запустите его вручную: luckybx site finish $d"
	# свои правила в .htaccess, кроме стандартных битриксовых (urlrewrite.php и передача Authorization)
	[[ -f "$www/.htaccess" ]] && grep -iE '^\s*(Redirect|RedirectMatch|RewriteRule|AuthType|Require|Deny|Allow)\b' "$www/.htaccess" \
		| grep -viE 'urlrewrite\.php|E=REMOTE_USER' | grep -q . \
		&& ui_warn "В .htaccess есть свои правила. nginx их не читает: если они нужны, включите Apache у сайта: luckybx site option $d apache on"
	[[ $remote == y ]] && imp_ssh -O exit "$IMP_FROM" 2>/dev/null
	# пока DNS смотрит на старый сервер, запросы Битрикса к самому себе должны приходить сюда
	site_hosts_add "$d"
	event site.import "$d" ok "перенос $d из $([[ $remote == y ]] && echo "$from:$path" || echo "$path")"
	ui_success "Сайт $d перенесён"
	echo "  Дальше:"
	echo "    1. Проверьте сайт до переключения DNS: в hosts на своём компьютере $(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+') $d"
	echo "    2. Переключите DNS домена на этот сервер. На самом сервере домен уже ведёт сюда (строка в /etc/hosts)."
	echo "    3. Сертификат: luckybx site cert $d le"
	echo "    4. На старом сервере выключите cron сайта, иначе агенты и рассылки будут работать в двух местах."
	echo "  Если за время проверки на старом сайте появились новые данные, перенос можно повторить: luckybx site del $d и снова import."
}

# дамп MySQL 8 на MariaDB: убрать то, чего MariaDB не понимает.
# imp_sql_filter check: ещё и проверить, что дамп дошёл до конца (код mysqldump по SSH теряется за gzip)
imp_sql_filter() {
	if [[ "${1:-}" == check ]]; then
		imp_sql_filter | awk '{print} /^-- Dump completed/{ok=1} END{exit !ok}'
	elif [[ "$(db_engine)" == percona ]]; then
		cat
	else
		sed -e "s#/\*!80016 DEFAULT ENCRYPTION='N' \*/##g"
	fi
}

# bxtool для одного сайта
comp_bx_sites_one() {
	local d="$1" out
	out=$(runuser -u "$BX_USER" -- env BXROOT="$(site_base "$d")/www" BXDOMAIN="$d" "$(php_bin "$(site_get "$d" PHP)")" \
		"$LBX_CODE/tools/bxtool.php" "$2" 2>&1)
	[[ "$(tail -n 1 <<<"$out")" == ok ]] || log "$d: $2: $out"
}
