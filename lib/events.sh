#!/bin/bash
# luckybx events: журнал событий (что делалось на сервере и чем кончилось).
# Пишет его event() из core.sh, здесь только чтение.

# ev_rows С_ЭПОХИ [ДОМЕН] [ДО_ЭПОХИ]: строки журнала с ts от С (включительно) до ДО (не включая),
# только этого сайта, если он задан
ev_rows() {
	[[ -f "$LBX_EVENTS" ]] || return 0
	awk -v since="$1" -v site="${2:-}" -v until="${3:-0}" '
		match($0, /"ts":[0-9]+/) {
			ts = substr($0, RSTART + 5, RLENGTH - 5) + 0
			if (ts < since + 0 || (until + 0 > 0 && ts >= until + 0)) next
			if (site != "" && index($0, "\"site\":\"" site "\"") == 0) next
			print
		}' "$LBX_EVENTS"
}

# ev_show: строки JSON в человеческий вид «время, итог, текст» (домен в тексте уже есть)
ev_show() {
	awk '
		function get(re, n,   s) {
			if (!match($0, re)) return ""
			s = substr($0, RSTART + n, RLENGTH - n - 1)
			gsub(/\\n|\\t/, " ", s); gsub(/\\"/, "\"", s); gsub(/\\\\/, "\\", s)
			return s
		}
		{
			t = get("\"time\":\"[^\"]*\"", 8)
			r = get("\"result\":\"[^\"]*\"", 10)
			x = get("\"text\":\"([^\"\\\\]|\\\\.)*\"", 8)
			m = (r == "ok") ? "✓" : (r == "fail") ? "✗" : "i"
			printf "  %s %s  %s  %s\n", substr(t, 6, 5), substr(t, 12, 5), m, x
		}'
}

cmd_events() {
	local dom="" hours=24 json=0 since rows n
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
	since=$(($(date +%s) - hours * 3600))
	rows=$(ev_rows "$since" "$dom")
	if ((json)); then
		printf '{%s,"hours":%s,"site":%s,"events":[%s]}\n' "$(api_head)" "$hours" "$(json_str "$dom")" "$(paste -sd, - <<<"$rows")"
		return 0
	fi
	if [[ -z "$rows" ]]; then
		ui_success "За $hours ч событий нет${dom:+ по $dom}"
		return 0
	fi
	n=$(wc -l <<<"$rows")
	echo
	ui_info "События за $hours ч${dom:+, $dom}"
	tail -n 50 <<<"$rows" | ev_show
	((n > 50)) && echo "  … показаны последние 50 из $n, остальные: luckybx events --json"
	return 0
}
