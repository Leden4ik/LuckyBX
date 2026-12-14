#!/bin/bash
# Поиск на сайтах. Движок выбирается у каждого сайта: luckybx site search ДОМЕН bitrix|mysql|sphinx|opensearch
#   bitrix      свой индекс Битрикса в таблицах базы, так по умолчанию
#   mysql       полнотекстовый индекс самой базы, отдельная программа не нужна
#   sphinx      отдельная лёгкая программа, lib/sphinx.sh: luckybx comp sphinx on
#   opensearch  отдельный сервер: необязательный компонент, luckybx comp search on
# OpenSearch слушает только 127.0.0.1, со своей защитой; у каждого сайта свой пользователь,
# которому доступны только индексы этого сайта.

OS_URL="https://127.0.0.1:9200"
SEARCH_SYN="$LBX_ETC/search-synonyms.txt"     # эти два файла правит владелец сервера
SEARCH_STOP="$LBX_ETC/search-stopwords.txt"
OS_MIN_MEM=4000   # меньше этого OpenSearch заметно теснит базу и PHP

os_admin_pass() {
	local p; p=$(conf_get LBX_OS_ADMIN)
	if [[ -z "$p" ]]; then
		# требования OpenSearch к паролю администратора: строчные, заглавные, цифра и спецсимвол
		p="Lb$(gen_password 12)!9"; conf_set LBX_OS_ADMIN "$p"
	fi
	echo "$p"
}
os_api() { # os_api МЕТОД ПУТЬ [JSON]
	curl -sk -m 30 -u "admin:$(os_admin_pass)" -H 'Content-Type: application/json' -X "$1" "$OS_URL$2" ${3:+-d "$3"}
}
os_ready() { curl -sk -m 5 -o /dev/null -w '%{http_code}' -u "admin:$(os_admin_pass)" "$OS_URL/" 2>/dev/null | grep -qx 200; }

# лишние плагины: из коробки их 25 на гигабайт, Битриксу нужен только плагин защиты
os_trim_plugins() {
	local bin=/usr/share/opensearch/bin/opensearch-plugin pl list
	[[ -x $bin ]] || return 0
	list=$("$bin" list 2>/dev/null)
	# сначала те, что зависят от других, потом базовые
	for pl in opensearch-skills opensearch-flow-framework opensearch-neural-search opensearch-search-relevance opensearch-ltr \
		opensearch-ml opensearch-knn opensearch-security-analytics opensearch-anomaly-detection opensearch-alerting \
		opensearch-reports-scheduler opensearch-observability opensearch-index-management opensearch-asynchronous-search \
		opensearch-cross-cluster-replication opensearch-geospatial opensearch-sql opensearch-notifications \
		opensearch-notifications-core opensearch-job-scheduler opensearch-performance-analyzer opensearch-custom-codecs \
		opensearch-system-templates opensearch-ubi query-insights; do
		grep -qx "$pl" <<<"$list" && "$bin" remove "$pl" >/dev/null 2>&1 && echo "убран плагин $pl"
	done
	systemctl disable -q --now opensearch-performance-analyzer 2>/dev/null || true
}

# куча: четверть памяти, но не меньше 512 МБ и не больше 4 ГБ
os_heap_render() {
	local heap; heap=$(conf_get LBX_SEARCH_HEAP $(( $(mem_mb) / 4 / 64 * 64 )))
	((heap < 512)) && heap=512; ((heap > 4096)) && heap=4096
	install -d -m 755 /etc/opensearch/jvm.options.d
	printf -- '-Xms%dm\n-Xmx%dm\n' "$heap" "$heap" >/etc/opensearch/jvm.options.d/luckybx-heap.options
}

stage_search() {
	set -e
	if [[ $OS_FAMILY == deb ]]; then
		curl -fsSL https://artifacts.opensearch.org/publickeys/opensearch-release.pgp | gpg --dearmor --yes -o /etc/apt/keyrings/opensearch.gpg
		echo "deb [signed-by=/etc/apt/keyrings/opensearch.gpg] https://artifacts.opensearch.org/releases/bundle/opensearch/3.x/apt stable main" \
			>/etc/apt/sources.list.d/opensearch.list
		pkg_update
	else
		curl -fsSL -o /etc/yum.repos.d/opensearch-3.x.repo https://artifacts.opensearch.org/releases/bundle/opensearch/3.x/opensearch-3.x.repo
	fi
	echo "vm.max_map_count=262144" >/etc/sysctl.d/90-luckybx-opensearch.conf
	sysctl -q -p /etc/sysctl.d/90-luckybx-opensearch.conf
	# пароль администратора задаётся при установке пакета, иначе пакет не ставится
	OPENSEARCH_INITIAL_ADMIN_PASSWORD="$(os_admin_pass)" pkg_install opensearch
	local c=/etc/opensearch/opensearch.yml
	grep -q '^# LuckyBX' "$c" || cat >>"$c" <<'EOF'

# LuckyBX
network.host: 127.0.0.1
http.port: 9200
discovery.type: single-node
EOF
	os_heap_render
	systemctl stop opensearch 2>/dev/null || true
	os_trim_plugins
	# после падения (например, от нехватки памяти) поднимается сам
	install -d -m 755 /etc/systemd/system/opensearch.service.d
	printf '[Service]
Restart=on-failure
RestartSec=15
' >/etc/systemd/system/opensearch.service.d/luckybx.conf
	systemctl daemon-reload
	systemctl enable -q opensearch
	systemctl restart opensearch
	local i
	for i in $(seq 60); do os_ready && break; sleep 5; done
	os_ready
	os_api GET "/_cluster/health" | grep -o '"status":"[a-z]*"'
}

# --- сайт --------------------------------------------------------------------------------------
declare -A SEARCH_TITLE=([bitrix]="встроенный" [mysql]="полнотекстовый в базе" [opensearch]="OpenSearch" [sphinx]="Sphinx")
site_os_name() { site_id "$1"; }   # имя пользователя и префикс индексов: строчные, цифры, подчёркивание
site_search_unit() { echo "luckybx-search-$(site_id "$1")"; }
site_search_log() { echo "$(site_base "$1")/logs/search.log"; }

# какой поиск выбран в самом Битриксе: его могли сменить и в админке
site_search_engine() {
	local d="$1" e
	[[ -n "$(site_link "$d")" ]] && d=$(site_link "$d")
	e=$(db_cli -N -e "SELECT VALUE FROM \`$(site_get "$d" DB_NAME)\`.b_option WHERE MODULE_ID='search' AND NAME='full_text_engine' LIMIT 1" 2>/dev/null)
	echo "${e:-bitrix}"
}
site_search_text() { local e; e=$(site_search_engine "$1"); echo "${SEARCH_TITLE[$e]:-$e}"; }

site_search_bx() { # site_search_bx ДОМЕН КОМАНДА [ИМЯ=ЗНАЧЕНИЕ...]
	local d="$1" cmd="$2"; shift 2
	runuser -u "$BX_USER" -- env BXROOT="$(site_base "$d")/www" BXDOMAIN="$d" "$@" \
		"$(php_bin "$(site_get "$d" PHP)")" -d memory_limit=1024M "$LBX_CODE/tools/bxtool.php" "$cmd" 2>&1
}

# пользователь OpenSearch, которому доступны только индексы этого сайта -> SEARCH_PASS
site_search_os_user() {
	local d="$1" n f
	n=$(site_os_name "$d"); f=$(site_conf "$d")
	SEARCH_PASS=$(site_get "$d" OS_PASS)
	[[ -n "$SEARCH_PASS" ]] || { SEARCH_PASS="Ls$(gen_password 12)!7"; conf_set OS_PASS "$SEARCH_PASS" "$f"; }
	os_api PUT "/_plugins/_security/api/roles/luckybx_$n" '{
	  "cluster_permissions": ["cluster_monitor", "cluster_composite_ops",
	    "indices:admin/index_template/get", "indices:admin/index_template/put", "indices:admin/index_template/delete"],
	  "index_permissions": [{"index_patterns": ["'"$n"'-*"], "allowed_actions": ["indices_all"]}]
	}' >>"$LBX_LOG"
	os_api PUT "/_plugins/_security/api/internalusers/$n" '{"password": "'"$SEARCH_PASS"'", "backend_roles": []}' >>"$LBX_LOG"
	os_api PUT "/_plugins/_security/api/rolesmapping/luckybx_$n" '{"users": ["'"$n"'"]}' >>"$LBX_LOG"
}
# правила владельца: создаются один раз и больше не перезаписываются
search_user_files() {
	[[ -f "$SEARCH_SYN" ]] || install -m 644 "$LBX_CODE/templates/search-synonyms.txt" "$SEARCH_SYN"
	[[ -f "$SEARCH_STOP" ]] || install -m 644 "$LBX_CODE/templates/search-stopwords.txt" "$SEARCH_STOP"
}

# search_rules ПАПКА: копия правил без комментариев и кривых строк. К русскому слову добавляются формы (айфона, айфону...)
search_rules() {
	local dir="$1"
	search_user_files
	sed 's/\r$//; s/^\xEF\xBB\xBF//; s/#.*//' "$SEARCH_STOP" | grep '[^[:space:]]' >"$dir/stopwords.txt" || true
	sed 's/\r$//; s/^\xEF\xBB\xBF//; s/#.*//' "$SEARCH_SYN" | LC_ALL=C awk '
		function trim(x) { gsub(/^[ \t]+|[ \t]+$/, "", x); return x }
		function y(x) { return x ~ /(г|к|х|ж|ш|щ|ч)$/ ? "и" : "ы" }
		function put(w) { if (!(w in seen)) { seen[w] = 1; print w " => " to } }
		(n = index($0, "=>")) > 1 {
			to = trim(substr($0, n + 2))
			# одна кривая строка, и OpenSearch не примет весь список
			if (to !~ /[0-9A-Za-z\200-\377]/ || to ~ /[,"\\]|=>/) next
			k = split(substr($0, 1, n - 1), list, ",")
			for (i = 1; i <= k; i++) {
				from = trim(list[i])
				if (from !~ /[0-9A-Za-z\200-\377]/ || from ~ /["\\]/) continue
				put(from)
				if (from ~ /[ -~]/) continue            # не одно русское слово: берётся как написано
				b = from
				if (from ~ /а$/) { sub(/а$/, "", b); put(b y(b)); put(b "у"); put(b "е"); put(b "ой") }
				else if (from ~ /я$/) { sub(/я$/, "", b); put(b "и"); put(b "ю"); put(b "е"); put(b "ей") }
				else if (from !~ /(о|е|ё|и|й|у|ы|э|ю|ь)$/) { put(b "а"); put(b "у"); put(b "ом"); put(b "е"); put(b y(b)); put(b "ов") }
			}
		}' >"$dir/synonyms.txt"
	chmod 644 "$dir/stopwords.txt" "$dir/synonyms.txt"
}

# Свои правила разбора текста: шаблон Битрикса описывает только поля, поэтому рядом ставится наш с приоритетом выше.
# Действует на индекс, который создаётся заново, то есть при полной сборке.
site_search_os_tpl() {
	local d="$1" n dir name json err=0
	n=$(site_os_name "$d"); dir=$(mktemp -d)
	search_rules "$dir"
	while IFS=$'\t' read -r name json; do
		printf '%s' "$json" >"$dir/tpl.json"
		os_api PUT "/_index_template/luckybx-$name" "@$dir/tpl.json" | tee -a "$LBX_LOG" | grep -q '"acknowledged":true' || err=1
	done < <(os_api GET "/_index_template/${n}-*-template" | "$(php_bin "$(site_get "$d" PHP)")" "$LBX_CODE/tools/ostpl.php" "$dir/synonyms.txt" "$dir/stopwords.txt" 2>>"$LBX_LOG")
	rm -rf "$dir"
	((err == 0)) && return 0
	# поиск останется таким, каким его настраивает сам Битрикс
	event site.search "$d" fail "сайт $d: OpenSearch не принял настройки поиска"
	os_api DELETE "/_index_template/luckybx-${n}-*" >>"$LBX_LOG"
}
# наших шаблонов нет или Битрикс обновил свои, а наши сделаны с прежних
site_search_os_stale() {
	local n out; n=$(site_os_name "$1")
	out=$(os_api GET "/_index_template/*${n}-*?filter_path=index_templates.name,index_templates.index_template.version" \
		| grep -oE "\"name\":\"(luckybx-)?${n}-[^\"]*\",\"index_template\":\{\"version\":[0-9]+" | sed -E 's/"name":"//; s/".*:/ /')
	[[ -n "$out" ]] || return 1
	[[ "$(grep '^luckybx-' <<<"$out" | sed 's/^luckybx-//' | sort)" != "$(grep -v '^luckybx-' <<<"$out" | sort)" ]]
}
# индексы и пользователь сайта в OpenSearch больше не нужны
site_search_os_drop() {
	local n; n=$(site_os_name "$1")
	[[ "$(comp_state search)" == y ]] || return 0
	os_api DELETE "/${n}-*?expand_wildcards=all" >>"$LBX_LOG"
	os_api DELETE "/_index_template/luckybx-${n}-*" >>"$LBX_LOG"
	os_api DELETE "/_plugins/_security/api/internalusers/$n" >>"$LBX_LOG"
	os_api DELETE "/_plugins/_security/api/rolesmapping/luckybx_$n" >>"$LBX_LOG"
	os_api DELETE "/_plugins/_security/api/roles/luckybx_$n" >>"$LBX_LOG"
}

# site_search_run ДОМЕН bitrix|mysql|sphinx|opensearch|reindex|quick: сама работа, ход пишется в logs/search.log
site_search_run() {
	local d="$1" act="$2" lf f was
	lf=$(site_search_log "$d"); f=$(site_conf "$d"); was=$(site_search_engine "$d")
	: >"$lf"; chown "$BX_USER:$BX_USER" "$lf"
	# у Sphinx полная сборка идёт в новую таблицу: так применяются правленые синонимы и новые настройки
	[[ $act == reindex ]] && site_sphinx_ours "$d" && act=sphinx
	case "$act" in
		reindex)
			if [[ $was == opensearch ]] && os_ready; then site_search_os_tpl "$d"; fi
			site_search_bx "$d" search-reindex >>"$lf" ;;
		quick) site_search_bx "$d" search-reindex BXQUICK=1 >>"$lf" ;;
		opensearch)
			site_search_os_user "$d"
			# сначала только подключение: Битрикс создаёт шаблоны, по ним делаются наши, потом идёт сборка индекса
			site_search_bx "$d" search-set BXENGINE=opensearch BXOSCONNECT=1 BXOSUSER="$(site_os_name "$d")" BXOSPASS="$SEARCH_PASS" BXOSURL="$OS_URL" >/dev/null \
				&& site_search_os_tpl "$d"
			site_search_bx "$d" search-set BXENGINE=opensearch BXOSUSER="$(site_os_name "$d")" BXOSPASS="$SEARCH_PASS" BXOSURL="$OS_URL" >>"$lf" ;;
		sphinx)
			if site_sphinx_new "$d"; then
				site_search_bx "$d" search-set BXENGINE=sphinx BXSPHINX="$SPHINX_ADDR" BXSPHINXTABLE="$(site_sphinx_name "$d")" >>"$lf"
			else
				echo "Sphinx не создал таблицу, подробности: journalctl -u $SPHINX_UNIT" >>"$lf"
			fi ;;
		*) site_search_bx "$d" search-set BXENGINE="$act" >>"$lf" ;;
	esac
	# движок уже мог смениться, даже если переиндексация потом упала
	conf_set SEARCH "$([[ "$(site_search_engine "$d")" == opensearch ]] && echo y || echo n)" "$f"
	if [[ "$(tail -n 1 "$lf")" != ok ]]; then
		[[ $act != sphinx ]] || site_sphinx_undo "$d"
		conf_set SEARCH_STATE "ошибка $(date '+%F %H:%M')" "$f"
		log "сайт $d: поиск $act: $(tail -n 3 "$lf" | sed 's/<[^>]*>//g' | tr '\n' ' ')"
		event site.search "$d" fail "сайт $d: поиск $act не включился"
		return 1
	fi
	[[ $was == opensearch && "$(site_search_engine "$d")" != opensearch ]] && site_search_os_drop "$d"
	if site_sphinx_ours "$d"; then site_sphinx_trim "$d"; else site_sphinx_trim "$d" all; fi
	conf_set SEARCH_STATE "$(date '+%F %H:%M')" "$f"
	event site.search "$d" ok "сайт $d: поиск $act: готово"
}

site_search_status() {
	local d="$1" out c
	echo "  Поиск:         $(site_search_text "$d")"
	out=$(site_search_bx "$d" search-status)
	[[ "$(tail -n 1 <<<"$out")" == ok ]] && sed '$d' <<<"$out" || ui_warn "Битрикс не ответил: $(tail -n 1 <<<"$out" | sed 's/<[^>]*>//g')"
	site_sphinx_ours "$d" && echo "  Записей в Sphinx: $(sphinx_sql "SELECT COUNT(*) FROM $(site_sphinx_name "$d")" || echo 'Sphinx не отвечает')"
	out=""; for c in catdoc pdftotext; do command -v "$c" >/dev/null || out+=" $c"; done
	echo "  Текст из doc, xls, ppt и pdf: $([[ -z "$out" ]] && echo 'читается' || echo "не читается, нет программ:$out")"
	if systemctl is-active -q "$(site_search_unit "$d")" 2>/dev/null; then
		ui_info "Сейчас идёт переиндексация: $(grep -v '^ok$' "$(site_search_log "$d")" 2>/dev/null | tail -n 1 | sed 's/^ *//')"
	else
		echo "  Переиндексация отсюда: $(site_get "$d" SEARCH_STATE 'ещё не запускалась')"
	fi
}

# site_search ДОМЕН [bitrix|mysql|sphinx|opensearch|reindex [quick]]
site_search() {
	local d="$1" act="${2:-status}" unit lf i
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -z "$(site_link "$d")" ]] || { ui_error "Поиск общий с сайтом $(site_link "$d"), настраивается там: luckybx site search $(site_link "$d")"; return 1; }
	[[ -n "$(site_get "$d" FINISHED)" ]] || { ui_error "Сначала установите Битрикс и выполните luckybx site finish $d"; return 1; }
	unit=$(site_search_unit "$d"); lf=$(site_search_log "$d")
	case "$act" in
		status) site_search_status "$d"; return ;;
		run) site_search_run "$d" "${3:-reindex}"; return ;;
		reindex) [[ "${3:-}" == quick ]] && act=quick ;;
		bitrix|mysql) ;;
		opensearch) [[ "$(comp_state search)" == y ]] || { ui_error "OpenSearch не включён. Сначала: luckybx comp search on"; return 1; } ;;
		sphinx) [[ "$(comp_state sphinx)" == y ]] || { ui_error "Sphinx не включён. Сначала: luckybx comp sphinx on"; return 1; } ;;
		*) ui_error "Нужно: luckybx site search $d [bitrix|mysql|sphinx|opensearch|reindex|reindex quick]"; return 1 ;;
	esac
	[[ "$act" == "$(site_search_engine "$d")" ]] && { ui_info "Этот поиск уже выбран. Собрать индекс заново: luckybx site search $d reindex"; return 0; }
	systemctl is-active -q "$unit" && { ui_info "Переиндексация уже идёт: luckybx site search $d"; return 0; }
	systemctl is-active -q "$(site_update_unit "$d")" && { ui_error "Сейчас обновляется Битрикс. Дождитесь конца: luckybx site update $d status"; return 1; }
	systemctl reset-failed "$unit" 2>/dev/null
	# отдельной службой: на большом сайте это часы, закрытый SSH работу не оборвёт
	systemd-run --quiet --unit="$unit" --description="LuckyBX: поиск на $d" --property=Nice=5 --setenv=NO_COLOR=1 \
		/usr/local/bin/luckybx --yes site search "$d" run "$act" || { ui_error "Не удалось запустить"; return 1; }
	ui_step "Сайт $d: собираю поисковый индекс"
	for i in $(seq 60); do systemctl is-active -q "$unit" || break; sleep 1; done
	if systemctl is-active -q "$unit"; then
		ui_info "Сайт большой, работа идёт дальше фоном. Ход: luckybx site search $d"
		return 0
	fi
	if [[ "$(tail -n 1 "$lf")" != ok ]]; then
		ui_error "Не получилось:"; sed 's/<[^>]*>//g' "$lf" | tail -n 5 >&2
		return 1
	fi
	grep -v '^ok$' "$lf" | tail -n 1
	ui_success "$d: поиск $(site_search_text "$d")"
}
