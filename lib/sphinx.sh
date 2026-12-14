#!/bin/bash
# Sphinx: поиск отдельной лёгкой программой, необязательный компонент (luckybx comp sphinx on).
# Битрикс умеет его сам, в базовой поставке. Ставлю готовую сборку с сайта Sphinx: она одна на все системы,
# в Debian и Ubuntu лежит версия 2016 года, на Alma и Rocky пакета нет.
# Слушает только 127.0.0.1; у каждого сайта своя таблица, они описаны в $SPHINX_CONF.
# Настройки таблицы: словарь русского языка, поиск по части слова, артикулы, синонимы, лишние слова.
# К готовой таблице новые правила не применяются, поэтому каждая полная сборка индекса идёт в новую таблицу
# (bx_сайт_g1, g2...) со своей копией правил, а прежняя потом удаляется. Другие сайты этого не замечают.

SPHINX_VER="3.9.1"
SPHINX_BUILD="3.9.1-141d2ea"
SPHINX_URL="${LBX_SPHINX_URL:-https://sphinxsearch.com/files}"
SPHINX_DIR="/opt/luckybx-sphinx"
SPHINX_DATA="/var/lib/luckybx-sphinx"
SPHINX_CONF="/etc/luckybx-sphinx.conf"
SPHINX_USER="luckybx-sphinx"
SPHINX_UNIT="luckybx-sphinx"
SPHINX_ADDR="127.0.0.1:9306"

sphinx_installed_ver() { cat "$SPHINX_DIR/VERSION" 2>/dev/null; }
# нынешняя таблица сайта: последняя из списка
site_sphinx_name() { local t; t=$(site_get "$1" SPHINX_TABLES); echo "${t##* }"; }

# sphinx_fetch АДРЕС ФАЙЛ СУММА
sphinx_fetch() {
	if ! curl -fsSL --retry 4 --retry-delay 10 --retry-all-errors --max-time 600 -o "$2" "$1"; then
		echo "не скачался файл $1"; return 1
	fi
	[[ "$(sha256sum "$2" | awk '{print $1}')" == "$3" ]] || { echo "контрольная сумма не совпадает: $1"; return 1; }
}

# программа: скачать, сверить сумму, положить. Сумма записана здесь, подменённый архив не встанет.
sphinx_install_bin() {
	local arch sum
	case "$(uname -m)" in
		x86_64) arch=linux-amd64-glibc2.17; sum=637b73b4b270bddb3924c01c9bb42851195f5cb2ccac1715af9f8ab46b69428d ;;
		aarch64) arch=linux-aarch64; sum=ef862d7bf624018294985139c09ca871f9e11515c98277a378d4fe4b4827fca6 ;;
		*) echo "для процессора $(uname -m) сборки Sphinx нет"; return 1 ;;
	esac
	install -d -m 755 "$SPHINX_DIR" "$SPHINX_DIR/new"
	sphinx_fetch "$SPHINX_URL/sphinx-$SPHINX_BUILD-$arch.tar.gz" "$SPHINX_DIR/new/sphinx.tar.gz" "$sum" || return 1
	tar xzf "$SPHINX_DIR/new/sphinx.tar.gz" -C "$SPHINX_DIR/new" --strip-components=2 --no-same-owner --wildcards '*/bin/searchd' \
		&& chmod 755 "$SPHINX_DIR/new/searchd" && mv -f "$SPHINX_DIR/new/searchd" "$SPHINX_DIR/searchd" \
		&& echo "$SPHINX_VER" >"$SPHINX_DIR/VERSION" || return 1
	rm -f /opt/luckybx-sphinx/new/sphinx.tar.gz
}

# словари для форм слов: с ними «человек» находит «люди», отсечение окончаний так не умеет
sphinx_install_dicts() {
	local f sum dir="$SPHINX_DATA/extra"
	install -d -o "$SPHINX_USER" -g "$SPHINX_USER" -m 750 "$SPHINX_DATA" "$dir"
	for f in ru en; do
		case "$f" in
			ru) sum=39170582188d95ec5d84502fe95253cc50cada7d3a88d290568e478345d08fbe ;;
			en) sum=2b0ae53ffb020f19a5d722ca04b18230502403f8787601ecd0a00146133b30d8 ;;
		esac
		[[ "$(sha256sum "$dir/$f.pak" 2>/dev/null | awk '{print $1}')" == "$sum" ]] && continue
		sphinx_fetch "$SPHINX_URL/dicts/$f.pak" "$dir/$f.pak.new" "$sum" || return 1
		chmod 644 "$dir/$f.pak.new"; mv -f "$dir/$f.pak.new" "$dir/$f.pak"
	done
}

# копия правил владельца для Sphinx. Имена постоянные: новые файлы он видит только после перезапуска,
# а правленые подхватывает на ходу
sphinx_rules() { search_rules "$SPHINX_DATA/extra"; }

# Описание одной таблицы. Поля те, что требует Битрикс. Правила regexp применяются и к тексту, и к запросу;
# обратная черта со знаком вопроса нужна, потому что Битрикс в запросе ставит её перед дефисом и дробью.
sphinx_table_conf() {
	local t="$1" f
	echo "index $t {"
	echo "	type = rt"
	for f in title body; do echo "	field = $f"; done
	for f in module_id item_id user_id entity_type_id entity_id param1_id param2_id date_change date_to date_from custom_rank; do echo "	attr_uint = $f"; done
	for f in module item entity_type entity param1 param2; do echo "	attr_string = $f"; done
	for f in tags right site param; do echo "	attr_uint_set = $f"; done
	cat <<'CONF'
	rt_mem_limit = 64M
	morphology = lemmatize_ru_all, lemmatize_en_all
	# е и ё не различаются; русская и английская буквы на одной клавише для поиска одна и та же:
	# так находится набранное не в той раскладке и артикулы, которые Битрикс сам «исправил» (rb37 в ки37)
	charset_table = 0..9, _, U+410..U+42F->U+430..U+44F, U+430..U+44F, U+401->U+435, U+451->U+435, U+51->U+439, U+71->U+439, U+57->U+446, U+77->U+446, U+45->U+443, U+65->U+443, U+52->U+43A, U+72->U+43A, U+54->U+435, U+74->U+435, U+59->U+43D, U+79->U+43D, U+55->U+433, U+75->U+433, U+49->U+448, U+69->U+448, U+4F->U+449, U+6F->U+449, U+50->U+437, U+70->U+437, U+41->U+444, U+61->U+444, U+53->U+44B, U+73->U+44B, U+44->U+432, U+64->U+432, U+46->U+430, U+66->U+430, U+47->U+43F, U+67->U+43F, U+48->U+440, U+68->U+440, U+4A->U+43E, U+6A->U+43E, U+4B->U+43B, U+6B->U+43B, U+4C->U+434, U+6C->U+434, U+5A->U+44F, U+7A->U+44F, U+58->U+447, U+78->U+447, U+43->U+441, U+63->U+441, U+56->U+43C, U+76->U+43C, U+42->U+438, U+62->U+438, U+4E->U+442, U+6E->U+442, U+4D->U+44C, U+6D->U+44C
	# часть слова: «холодил», «B509»
	min_infix_len = 3
	expand_keywords = 1
	# артикулы: RB37A5200SA, W712/75
	blend_mixed_codes = 1
	blend_mode = trim_none, prefix_tokens, suffix_tokens
	# GA-B509 и GAB509, 5W-40 и 5W40, iPhone15 и iPhone 15, 205/55 R16 и 205/55R16
	regexp_filter = (?i)([a-zа-яё]+\d*)\\?-([a-zа-яё]*\d) => \1\2
	regexp_filter = (?i)(\d+[a-zа-яё])\\?-(\d) => \1\2
	regexp_filter = (?i)([a-zа-яё]{4,})(\d) => \1 \2
	regexp_filter = (?i)(\d{3})\\?/(\d{2}) ?[rкр](\d{2}) => \1 \2 r\3
	# 160x200 и 160х200 (русская буква), G-Shock и GShock, Wi-Fi и WiFi
	regexp_filter = (?i)(\d) ?[xх×] ?(\d) => \1x\2
	regexp_filter = (?i)\b([a-z]|wi|hi)\\?-([a-z]{2,}) => \1\2
	stopwords_unstemmed = 1
CONF
	# пустой файл Sphinx не принимает
	[[ ! -s "$SPHINX_DATA/extra/stopwords.txt" ]] || echo "	stopwords = stopwords.txt"
	[[ ! -s "$SPHINX_DATA/extra/synonyms.txt" ]] || echo "	mappings = synonyms.txt"
	echo "}"
}
sphinx_render() {
	local d t
	{
		echo "# LuckyBX. Файл пишется заново, свои правила: $SEARCH_SYN и $SEARCH_STOP"
		for d in $(site_list); do for t in $(site_get "$d" SPHINX_TABLES); do sphinx_table_conf "$t"; done; done
		printf 'common {\n\tdatadir = %s\n}\nsearchd {\n\tlisten = %s:mysql\n\tquery_log = no\n}\n' "$SPHINX_DATA" "$SPHINX_ADDR"
	} >"$SPHINX_CONF.new"
	chmod 644 "$SPHINX_CONF.new"; mv -f "$SPHINX_CONF.new" "$SPHINX_CONF"
}

# новая таблица сайта, без остановки Sphinx: её имя становится последним в SPHINX_TABLES
site_sphinx_new() {
	local d="$1" f old n t i
	f=$(site_conf "$d"); old=$(site_get "$d" SPHINX_TABLES)
	n=$(site_get "$d" SPHINX_GEN 0); n=$((n + 1))
	t="bx_$(site_id "$d")_g$n"      # с bx_, потому что имя с цифры Sphinx не примет
	sphinx_rules
	conf_set SPHINX_GEN "$n" "$f"; conf_set SPHINX_TABLES "${old:+$old }$t" "$f"
	sphinx_render
	systemctl reload "$SPHINX_UNIT"
	for i in $(seq 20); do sphinx_has "$t" && return 0; sleep 1; done
	systemctl restart "$SPHINX_UNIT"      # на ходу не подхватил
	for i in $(seq 20); do sphinx_has "$t" && return 0; sleep 1; done
	event site.search "$d" fail "сайт $d: Sphinx не создал таблицу $t"
	conf_set SPHINX_TABLES "$old" "$f"; sphinx_render
	return 1
}
# site_sphinx_trim ДОМЕН [all]: удалить прежние таблицы сайта, с all и нынешнюю
site_sphinx_trim() {
	local d="$1" f t list keep=""
	f=$(site_conf "$d"); list=$(site_get "$d" SPHINX_TABLES)
	[[ -n "$list" ]] || return 0
	[[ "${2:-}" == all ]] || keep="${list##* }"
	[[ "$list" != "$keep" ]] || return 0
	conf_set SPHINX_TABLES "$keep" "$f"
	sphinx_render
	for t in $list; do
		[[ "$t" == "$keep" ]] || sphinx_table_rm "$t"
	done
	if systemctl is-active -q "$SPHINX_UNIT"; then systemctl reload "$SPHINX_UNIT"; fi
	return 0
}
# смена таблицы не удалась: если Битрикс остался на прежней, новая не нужна
site_sphinx_undo() {
	local d="$1" f list t
	f=$(site_conf "$d"); list=$(site_get "$d" SPHINX_TABLES); t="${list##* }"
	[[ -n "$t" && "$(site_sphinx_opt "$d" sphinx_index_name)" != "$t" ]] || return 0
	if [[ "$list" == *" "* ]]; then list="${list% *}"; else list=""; fi
	conf_set SPHINX_TABLES "$list" "$f"
	sphinx_render; sphinx_table_rm "$t"
}
sphinx_table_rm() {
	local t="$1"
	# имя пишем сами, но перед удалением каталога проверяем ещё раз
	[[ "$t" =~ ^bx_[a-z0-9_]+_g[0-9]+$ ]] || return 1
	if systemctl is-active -q "$SPHINX_UNIT" && sphinx_has "$t"; then sphinx_sql "DROP TABLE $t"; fi
	# журнал таблицы тоже: по нему Sphinx при запуске заводит пустую папку снова
	rm -rf "/var/lib/luckybx-sphinx/indexes/$t" "/var/lib/luckybx-sphinx/binlogs/$t.binlog".*
	return 0
}

# sphinx_sql ЗАПРОС: выполнить запрос, строки через табуляцию. Через PHP: клиент базы для этого не нужен.
sphinx_sql() {
	local v; v=$(php_versions_installed | tail -n 1) || true   # под pipefail список версий кончается кодом 1
	"$(php_bin "$v")" -r 'mysqli_report(MYSQLI_REPORT_OFF); $m = mysqli_init(); [$h, $p] = explode(":", $argv[1]);
		if (!@$m->real_connect($h, "", "", "", (int)$p)) exit(1);
		$r = $m->query($argv[2]); if ($r === false) { fwrite(STDERR, $m->error . "\n"); exit(1); }
		if (is_object($r)) while ($a = $r->fetch_row()) echo implode("\t", $a), "\n";' "$SPHINX_ADDR" "$1" 2>>"$LBX_LOG"
}
sphinx_ready() { sphinx_sql "SHOW TABLES" >/dev/null; }
sphinx_has() { [[ -n "$1" ]] && sphinx_sql "SHOW TABLES" | cut -f1 | grep -x "$1" >/dev/null; }

stage_sphinx() {
	set -e
	id "$SPHINX_USER" >/dev/null 2>&1 || useradd -r -M -d "$SPHINX_DATA" -s "$(command -v nologin || echo /usr/sbin/nologin)" "$SPHINX_USER"
	# сборке Sphinx нужна библиотека OpenMP, на чистой Ubuntu 24.04 её нет
	if [[ $OS_FAMILY == deb ]]; then pkg_install libgomp1; else pkg_install libgomp; fi
	[[ "$(sphinx_installed_ver)" == "$SPHINX_VER" && -x "$SPHINX_DIR/searchd" ]] || sphinx_install_bin
	local miss
	miss=$(ldd "$SPHINX_DIR/searchd" 2>&1 | awk '/not found/ {print $1}' | xargs)
	[[ -z "$miss" ]] || { echo "Sphinx не запустится, в системе нет библиотек: $miss"; return 1; }
	if ! systemctl is-active -q "$SPHINX_UNIT" && ss -ltnH | awk '{print $4}' | grep -qE "[:.]${SPHINX_ADDR##*:}\$"; then
		echo "порт ${SPHINX_ADDR##*:} занят другой программой, Sphinx на нём не запустится"; return 1
	fi
	sphinx_install_dicts
	sphinx_rules
	sphinx_render
	tpl_render "$LBX_TPL/luckybx-sphinx.service" "USER=$SPHINX_USER" "DIR=$SPHINX_DIR" "CONF=$SPHINX_CONF" "DATA=$SPHINX_DATA" \
		>"/etc/systemd/system/$SPHINX_UNIT.service"
	install -m 644 "$LBX_TPL/luckybx-sphinx-rescue.service" /etc/systemd/system/luckybx-sphinx-rescue.service
	systemctl daemon-reload
	systemctl reset-failed "$SPHINX_UNIT" 2>/dev/null || true
	svc_on "$SPHINX_UNIT"
	local i
	for i in $(seq 30); do sphinx_ready && break; sleep 1; done
	sphinx_ready
	echo "Sphinx $(sphinx_installed_ver) работает"
}

# после обновления LuckyBX: новая версия Sphinx и новые настройки таблиц.
# Настройки уже собранной таблицы сменятся при следующей полной сборке индекса.
sphinx_upgrade() {
	systemctl is-enabled -q "$SPHINX_UNIT" 2>/dev/null || return 0
	local old; old=$(md5sum <"$SPHINX_CONF")
	sphinx_install_dicts && sphinx_rules && sphinx_render || return 1
	if [[ "$(sphinx_installed_ver)" == "$SPHINX_VER" ]]; then
		[[ "$(md5sum <"$SPHINX_CONF")" != "$old" ]] || return 0
	else
		sphinx_install_bin || return 1
	fi
	systemctl restart "$SPHINX_UNIT"
}

# Sphinx не поднялся сам (запускает systemd). Пока он лежит, сайт не может сохранить ни один материал: очереди,
# как для OpenSearch, у Битрикса для него нет. Пробуем ещё раз и, если не вышло, переводим сайты на встроенный поиск.
sphinx_rescue() {
	local d i list=""
	for i in $(seq 15); do sphinx_ready && return 0; sleep 2; done
	systemctl reset-failed "$SPHINX_UNIT" 2>/dev/null; systemctl start "$SPHINX_UNIT" 2>/dev/null
	for i in $(seq 10); do sphinx_ready && return 0; sleep 1; done
	systemctl disable -q --now "$SPHINX_UNIT"
	conf_set LBX_SPHINX n
	for d in $(site_list); do
		[[ -z "$(site_link "$d")" ]] && site_sphinx_ours "$d" || continue
		systemctl stop "$(site_search_unit "$d")" 2>/dev/null; systemctl reset-failed "$(site_search_unit "$d")" 2>/dev/null
		# сайт сохраняет материалы сразу, индекс на большом сайте собирается дольше
		systemd-run --quiet --unit="$(site_search_unit "$d")" --description="LuckyBX: поиск на $d" --property=Nice=5 --setenv=NO_COLOR=1 \
			/usr/local/bin/luckybx --yes site search "$d" run bitrix && list+=" $d"
	done
	event search.sphinx "" fail "Sphinx не поднялся, выключен; на встроенный поиск перешли:${list:- нет таких сайтов}"
	notify_send "$(hostname -f): Sphinx не поднялся" "Sphinx не запускается, поэтому я его выключил. На встроенный поиск перешли сайты:${list:- нет таких}. Причина: journalctl -u $SPHINX_UNIT. Вернуть: luckybx comp sphinx on, потом luckybx site search ДОМЕН sphinx." || true
}

# сайт ищет через наш Sphinx, а не через чужой сервер, который владелец вписал в админке сам
site_sphinx_ours() {
	[[ "$(site_search_engine "$1")" == sphinx ]] || return 1
	[[ "$(site_sphinx_opt "$1" sphinx_connection)" == "$SPHINX_ADDR" ]]
}
# site_sphinx_opt ДОМЕН ИМЯ: настройка поиска из базы сайта
site_sphinx_opt() {
	db_cli -N -e "SELECT VALUE FROM \`$(site_get "$1" DB_NAME)\`.b_option WHERE MODULE_ID='search' AND NAME='$2' LIMIT 1" 2>/dev/null
}
# таблица пустая, хотя материалы у сайта есть: папка с данными потерялась, и поиск молча ничего не находит
site_sphinx_empty() {
	local t; t=$(site_sphinx_name "$1")
	systemctl is-active -q "$(site_search_unit "$1")" 2>/dev/null && return 1
	[[ "$(sphinx_sql "SELECT COUNT(*) FROM $t")" == 0 ]] || return 1
	[[ -n "$(db_cli -N -e "SELECT ID FROM \`$(site_get "$1" DB_NAME)\`.b_search_content LIMIT 1" 2>/dev/null)" ]]
}
