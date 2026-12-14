#!/bin/bash
# Ошибки сайтов за период, одинаковые склеены: сколько раз, первый и последний раз, пример.
#   luckybx errors [ДОМЕН] [--hours N] [--json]
# Источники: журнал PHP сайта (logs/php-error.log), журнал ошибок nginx сайта и журнал исключений
# Битрикса, если он включён в bitrix/.settings.php (exception_handling → log → settings → file).
# Читается хвост каждого журнала, не больше ERR_TAIL_MB, так что на огромных файлах это быстро.
# В примерах почты, адреса посетителей, длинные числа и значения параметров запроса заменяются,
# ключ склейки без чисел.

ERR_TAIL_MB=20

# хвост файла не больше ERR_TAIL_MB
err_tail() { [[ -r "$1" ]] && tail -c "$((ERR_TAIL_MB * 1024 * 1024))" "$1" 2>/dev/null; }

# файл журнала исключений Битрикса из .settings.php или пусто
err_bx_log() {
	local d="$1" root f v
	root="$(site_base "$d")/www"
	[[ -f "$root/bitrix/.settings.php" ]] || return 0
	v=$(site_get "$d" PHP)
	f=$("$(php_bin "${v:-8.2}")" -r '
		$s = @include $argv[1];
		$f = $s["exception_handling"]["value"]["log"]["settings"]["file"] ?? "";
		echo is_string($f) ? $f : "";' "$root/bitrix/.settings.php" 2>/dev/null)
	[[ -n "$f" ]] || return 0
	[[ "$f" == /* ]] || f="$root/$f"
	[[ -f "$f" ]] && echo "$f"
}

# Разбор журналов одного сайта: строки ИСТОЧНИК\tУРОВЕНЬ\tКЛЮЧ\tВРЕМЯ\tПРИМЕР, время «ГГГГ-ММ-ДД ЧЧ:ММ:СС».
# $2 = граница «ГГГГ-ММ-ДД ЧЧ:ММ:СС», раньше неё записи пропускаются.
err_site_rows() {
	local d="$1" since="$2" f
	# журнал PHP: [14-Dec-2026 10:00:00 Europe/Moscow] PHP Fatal error:  сообщение in файл:строка
	f="$(site_base "$d")/logs/php-error.log"
	err_tail "$f" | awk -v since="$since" -v src=php '
		BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i = 1; i <= 12; i++) M[m[i]] = sprintf("%02d", i) }
		/^\[[0-9][0-9]-[A-Z][a-z][a-z]-[0-9][0-9][0-9][0-9] [0-9:]+/ {
			t = substr($1, 9, 4) "-" M[substr($1, 5, 3)] "-" substr($1, 2, 2) " " $2
			if (t < since) next
			msg = $0; sub(/^\[[^]]*\] /, "", msg)
			lvl = "warning"
			if (msg ~ /^PHP (Fatal|Parse) error/ || msg ~ /^PHP Fatal/) lvl = "fatal"
			else if (msg ~ /^PHP Notice|^PHP Deprecated/) lvl = "notice"
			else if (msg !~ /^PHP Warning/) lvl = "other"
			print src "\t" lvl "\t" msg "\t" t
		}'
	# журнал nginx: 2026/12/14 10:00:00 [error] 123#123: *456 сообщение, client: …, server: …
	f="/var/log/nginx/$d-error.log"
	err_tail "$f" | awk -v since="$since" -v src=nginx '
		/^[0-9][0-9][0-9][0-9]\/[0-9][0-9]\/[0-9][0-9] [0-9:]+ \[/ {
			t = $1 " " $2; gsub(/\//, "-", t)
			if (t < since) next
			lvl = $3; gsub(/[][]/, "", lvl)
			if (lvl == "notice" || lvl == "info" || lvl == "debug") next
			msg = $0; sub(/^[^]]*\] [0-9]+#[0-9]+: (\*[0-9]+ )?/, "", msg)
			print src "\t" lvl "\t" msg "\t" t
		}'
	# журнал исключений Битрикса: блоки, разделённые строкой из дефисов; первая строка с датой
	f=$(err_bx_log "$d")
	[[ -n "$f" ]] && err_tail "$f" | awk -v since="$since" -v src=bitrix '
		/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9:]+/ { t = $1 " " $2; head = $0; n = 1; next }
		/^-+$/ { t = ""; next }
		t != "" && n == 1 {
			n = 2
			if (t < since) next
			typ = head; sub(/^.* - /, "", typ); sub(/ +$/, "", typ)
			print src "\terror\t" typ ": " $0 "\t" t
		}'
	return 0
}

# Склейка: на входе строки ИСТОЧНИК\tУРОВЕНЬ\tСООБЩЕНИЕ\tВРЕМЯ, на выходе
# ЧИСЛО\tИСТОЧНИК\tУРОВЕНЬ\tПЕРВЫЙ\tПОСЛЕДНИЙ\tПРИМЕР, частые сверху
err_group() {
	awk -F'\t' '
		function clean(s) {
			gsub(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]+/, "<email>", s)
			gsub(/client: [^,]+/, "client: <ip>", s)
			gsub(/=[^&" ,]+/, "=<v>", s)
			gsub(/[0-9][0-9][0-9][0-9][0-9][0-9]+/, "<n>", s)
			return s
		}
		function key(s) {
			s = clean(s)
			gsub(/client: [^,]+/, "", s); gsub(/, (request|referrer|host|upstream): .*$/, "", s)
			gsub(/[0-9]+/, "N", s)
			return s
		}
		{
			k = $1 "\t" $2 "\t" key($3)
			c[k]++
			if (!(k in f) || $4 < f[k]) f[k] = $4
			if (!(k in l) || $4 >= l[k]) { l[k] = $4; ex[k] = clean($3) }
		}
		END { for (k in c) { split(k, p, "\t"); print c[k] "\t" p[1] "\t" p[2] "\t" f[k] "\t" l[k] "\t" substr(ex[k], 1, 400) } }' | sort -t$'\t' -k1,1nr
}

# luckybx errors [ДОМЕН] [--hours N] [--json]
cmd_errors() {
	local dom="" hours=24 json=0 a list since d rows any=0
	while (($#)); do
		case "$1" in
			--json) json=1 ;;
			--hours) hours="${2:-}"; shift ;;
			-*) ui_error "Неизвестный ключ: $1"; return 1 ;;
			*) dom="${1,,}" ;;
		esac
		shift
	done
	[[ "$hours" =~ ^[0-9]{1,4}$ && "$hours" -gt 0 ]] || { ui_error "Часов: число от 1 до 9999"; return 1; }
	if [[ -n "$dom" ]]; then
		site_exists "$dom" || { ui_error "Сайта $dom нет"; return 1; }
		list="$dom"
	else
		list=$(site_list)
	fi
	since=$(date -d "-$hours hours" '+%F %T')
	if ((json)); then
		local out=() items
		for d in $list; do
			items=$(err_site_rows "$d" "$since" | err_group | head -n 100 | while IFS=$'\t' read -r a s lvl f l ex; do
				printf '{"count":%s,"source":%s,"level":%s,"first":%s,"last":%s,"sample":%s},' \
					"$a" "$(json_str "$s")" "$(json_str "$lvl")" "$(json_str "$f")" "$(json_str "$l")" "$(json_str "$ex")"
			done)
			out+=("$(printf '{"domain":%s,"errors":[%s]}' "$(json_str "$d")" "${items%,}")")
		done
		local IFS=,
		printf '{%s,"hours":%s,"sites":[%s]}\n' "$(api_head)" "$hours" "${out[*]}"
		return 0
	fi
	for d in $list; do
		rows=$(err_site_rows "$d" "$since" | err_group)
		[[ -n "$rows" ]] || continue
		any=1
		echo
		ui_info "$d: ошибки за $hours ч"
		head -n 20 <<<"$rows" | while IFS=$'\t' read -r a s lvl f l ex; do
			printf '  %5s  %-6s %-8s %s … %s\n         %s\n' "$a" "$s" "$lvl" "${f:5:11}" "${l:5:11}" "${ex:0:200}"
		done
		local n; n=$(wc -l <<<"$rows")
		((n > 20)) && echo "  … и ещё разных: $((n - 20))"
	done
	((any)) || ui_success "Ошибок за $hours ч нет"
	return 0
}
