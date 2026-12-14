#!/bin/bash
# Общие вещи: пути, журнал, файл настроек, состояние этапов, пароли, шаблоны.

LBX_VERSION="0.1.2"
LBX_ETC="${LBX_ETC:-/etc/luckybx}"
LBX_CONF="$LBX_ETC/luckybx.conf"
LBX_STATE="$LBX_ETC/state"
LBX_SITES="$LBX_ETC/sites"
LBX_SSL="$LBX_ETC/ssl"
LBX_LOG_DIR="${LBX_LOG_DIR:-/var/log/luckybx}"
LBX_LOG="$LBX_LOG_DIR/luckybx.log"
LBX_OPT="${LBX_OPT:-/opt/luckybx}"
BX_USER="bitrix"
BX_HOME="/home/bitrix"
BX_SITES_DIR="$BX_HOME/sites"
LBX_RUN="/run/luckybx"

# SETUP_LOG читает ui_spin: туда уходит вывод долгих команд
SETUP_LOG="$LBX_LOG"

# строка в JSON: кавычки, обратная косая, переводы строк и табуляция
json_str() {
	local s="$1"
	s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}; s=${s//$'\t'/\\t}
	printf '"%s"' "$s"
}
log() { [[ -d "$LBX_LOG_DIR" ]] && printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LBX_LOG"; return 0; }
# Журнал событий: строка JSON на событие, читают luckybx events и агент кабинета.
# Ключи постоянные: time, ts, type, site, result (ok, fail, info), text, by (console, auto, cloud).
LBX_EVENTS="$LBX_LOG_DIR/events.jsonl"
EV_MAX_KB=2048   # файл больше: оставляем свежую половину строк
# event ТИП САЙТ РЕЗУЛЬТАТ ТЕКСТ; текст уходит и в обычный журнал
event() {
	local type="$1" site="$2" res="$3" text="$4" by="${LBX_BY:-}" t ts n
	log "$text"
	[[ -d "$LBX_LOG_DIR" ]] || return 0
	[[ -n "$by" ]] || { if [[ -t 0 ]]; then by=console; else by=auto; fi; }
	read -r t ts < <(date '+%FT%T%:z %s')
	(umask 027; printf '{"time":"%s","ts":%s,"type":%s,"site":%s,"result":%s,"text":%s,"by":%s}\n' "$t" "$ts" \
		"$(json_str "$type")" "$(json_str "$site")" "$(json_str "$res")" "$(json_str "$text")" "$(json_str "$by")" >>"$LBX_EVENTS")
	if (($(stat -c %s "$LBX_EVENTS" 2>/dev/null || echo 0) > EV_MAX_KB * 1024)); then
		n=$(wc -l <"$LBX_EVENTS")
		(umask 027; tail -n $((n / 2)) "$LBX_EVENTS" >"$LBX_EVENTS.tmp") && mv -f "$LBX_EVENTS.tmp" "$LBX_EVENTS"
	fi
	return 0
}
# предупреждения, которые этапы пишут в журнал, показываем человеку в конце установки
LBX_WARN_FILE="$LBX_LOG_DIR/warnings.txt"
warn_later() { echo "$*" >>"$LBX_WARN_FILE"; echo "ВНИМАНИЕ: $*"; }
warn_show() {
	[[ -s "$LBX_WARN_FILE" ]] || return 0
	echo; local l
	while IFS= read -r l; do ui_warn "$l"; done <"$LBX_WARN_FILE"
	rm -f "$LBX_WARN_FILE"
}
die() { ui_error "$*"; log "ОШИБКА: $*"; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || { echo "Нужны права root" >&2; exit 1; }; }

core_init() {
	umask 022
	install -d -m 755 "$LBX_ETC" "$LBX_LOG_DIR"
	install -d -m 700 "$LBX_SITES" "$LBX_SSL"
	[[ -f "$LBX_CONF" ]] || { : >"$LBX_CONF"; chmod 600 "$LBX_CONF"; }
	[[ -f "$LBX_STATE" ]] || : >"$LBX_STATE"
}

# --- файл настроек: строки KEY="значение" --------------------------------------
# conf_get КЛЮЧ [по умолчанию] [файл]
conf_get() {
	local key="$1" def="${2:-}" file="${3:-$LBX_CONF}" v
	v=$(grep -m1 -oP "^${key}=\"\\K[^\"]*" "$file" 2>/dev/null) || v=""
	printf '%s' "${v:-$def}"
}
# conf_set КЛЮЧ ЗНАЧЕНИЕ [файл]
conf_set() {
	local key="$1" val="$2" file="${3:-$LBX_CONF}" tmp
	[[ -f "$file" ]] || { : >"$file"; chmod 600 "$file"; }
	tmp=$(mktemp "${file}.XXXXXX") || return 1
	# grep без совпадений возвращает 1; под set -e в этапах это не должно быть ошибкой
	grep -v "^${key}=" "$file" >"$tmp" || true
	printf '%s="%s"\n' "$key" "$val" >>"$tmp"
	chmod --reference="$file" "$tmp" && mv -f "$tmp" "$file"
}

# site_young ДОМЕН: сайт создан меньше полутора суток назад, свежих копий от него ещё не ждём
site_young() {
	local at; at=$(conf_get CREATED_AT "" "$LBX_SITES/$1.conf")
	[[ "$at" =~ ^[0-9]+$ ]] && (($(date +%s) - at < 129600))
}

state_get() { grep -m1 -oP "^$1=\\K.*" "$LBX_STATE" 2>/dev/null || true; }
state_set() {
	local tmp; tmp=$(mktemp "${LBX_STATE}.XXXXXX") || return 1
	grep -v "^$1=" "$LBX_STATE" >"$tmp" || true; printf '%s=%s\n' "$1" "$2" >>"$tmp"; mv -f "$tmp" "$LBX_STATE"
}

# openssl вместо tr|head: под pipefail head рвёт трубу, и команда «падает» с кодом 141
gen_password() { openssl rand -hex "${1:-16}"; }
# пароль базы сайта: сканер безопасности Битрикса хочет буквы обоих регистров и знаки препинания.
# Знаки только такие, что не требуют экранирования ни в SQL в одинарных кавычках, ни в PHP, ни в наших "…" файлах.
rand_char() { local s="$1" n; n=$(od -An -N2 -tu2 /dev/urandom); printf '%s' "${s:$((n % ${#s})):1}"; }
gen_db_password() {
	local out c i
	out=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 16)
	for c in "$(rand_char ABCDEFGHJKLMNPQRSTUVWXYZ)" "$(rand_char abcdefghijkmnopqrstuvwxyz)" "$(rand_char 23456789)" \
		"$(rand_char '-_.:+=@')" "$(rand_char '-_.:+=@')"; do
		# не в самое начало: пароль с «-» впереди командная строка примет за ключ
		i=$((1 + $(od -An -N2 -tu2 /dev/urandom) % ${#out}))
		out="${out:0:i}$c${out:i}"
	done
	printf '%s' "$out"
}

mem_mb() { awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo; }
# занято = всего минус доступно. Столбец used у free разные версии procps считают по-разному
# (на Alma 10 так же, на Ubuntu 22.04 без кеша), и на разных ОС цифры не сравнить.
mem_text() {
	awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^SwapTotal:/{st=$2} /^SwapFree:/{sf=$2}
		END{printf "занято %d из %d МБ, доступно %d, своп %d МБ", (t-a)/1024, t/1024, a/1024, (st-sf)/1024}' /proc/meminfo
}
cpu_n() { nproc 2>/dev/null || echo 1; }

# tpl_render ФАЙЛ КЛЮЧ=значение ... : подставляет @КЛЮЧ@ и печатает результат
tpl_render() {
	local file="$1"; shift
	local text kv
	text=$(<"$file") || return 1
	for kv in "$@"; do text=${text//"@${kv%%=*}@"/"${kv#*=}"}; done
	printf '%s\n' "$text"
}

# --- этапы установки -----------------------------------------------------------
LBX_STAGES=()        # имена по порядку
declare -A LBX_STAGE_TITLE=()
# stage_register имя "Заголовок": функция этапа называется stage_<имя>
stage_register() { LBX_STAGES+=("$1"); LBX_STAGE_TITLE["$1"]="$2"; }

# run_stage имя: выполняет этап, пишет в журнал и запоминает результат.
# Готовый этап при повторном запуске пропускается, если не задан LBX_FORCE=1.
run_stage() {
	local name="$1" title="${LBX_STAGE_TITLE[$1]}" rc t0
	if [[ "$(state_get "$name")" == done && "${LBX_FORCE:-0}" != 1 ]]; then
		ui_success "$title: уже сделано"
		return 0
	fi
	ui_step "$title"
	pkg_busy_note
	LBX_CUR_STAGE="$name"
	log "=== этап $name: начало"
	t0=$SECONDS
	# в подоболочке: этапы включают set -e, и это не должно касаться вызывающего кода.
	# Если выше по вызовам стоит «||», «&&» или if (меню, luckybx comp), bash set -e в этапе не соблюдает,
	# и этап доходил бы до конца после ошибки. Тогда этап идёт отдельным процессом luckybx.
	if ( set -e; false; true ) 2>/dev/null; then
		LBX_ETC="$LBX_ETC" LBX_LOG_DIR="$LBX_LOG_DIR" LBX_OPT="$LBX_OPT" bash "$LBX_CODE/luckybx" stage-run "$name" >>"$LBX_LOG" 2>&1
	else
		( "stage_$name" ) >>"$LBX_LOG" 2>&1
	fi
	rc=$?
	LBX_CUR_STAGE=""
	if ((rc == 0)); then
		state_set "$name" done
		log "=== этап $name: готово за $((SECONDS - t0)) с"
		ui_success "$title: готово ($((SECONDS - t0)) с)"
	else
		state_set "$name" failed
		log "=== этап $name: ошибка, код $rc"
		ui_error "$title: ошибка. Последние строки журнала $LBX_LOG:"
		tail -n 15 "$LBX_LOG" | sed 's/^/    /' >&2
	fi
	return $rc
}

# Ctrl+C: этап, на котором прервали, отмечается незавершённым, повторный запуск начнёт с него
lbx_on_interrupt() {
	trap - INT
	echo
	if [[ -n "${LBX_CUR_STAGE:-}" ]]; then
		state_set "$LBX_CUR_STAGE" failed
		log "прервано на этапе $LBX_CUR_STAGE"
		ui_warn "Прервано на этапе «${LBX_STAGE_TITLE[$LBX_CUR_STAGE]}». Запустите install.sh снова: продолжит с этого этапа."
	else
		ui_warn "Прервано."
	fi
	exit 130
}

# настройки под память и ядра; значения можно переопределить в luckybx.conf
tune_calc() {
	local m c; m=$(mem_mb); c=$(cpu_n)
	if ((m < 3000)); then TUNE_OPCACHE=256; TUNE_INTERNED=32; else TUNE_OPCACHE=512; TUNE_INTERNED=64; fi
	# процесс PHP у Битрикса занимает 40–60 МБ; на ядро больше шести одновременно не нужно
	local by_mem=$((m * 35 / 100 / 60)) by_cpu=$((c * 6))
	TUNE_FPM_MAX=$((by_mem < by_cpu ? by_mem : by_cpu)); ((TUNE_FPM_MAX < 4)) && TUNE_FPM_MAX=4
	if ((m < 4000)); then TUNE_INNODB=$((m * 20 / 100)); else TUNE_INNODB=$((m * 30 / 100)); fi
	TUNE_INNODB=$((TUNE_INNODB / 128 * 128)); ((TUNE_INNODB < 256)) && TUNE_INNODB=256
	TUNE_REDIS_CACHE=$((m / 16 / 16 * 16)); ((TUNE_REDIS_CACHE < 128)) && TUNE_REDIS_CACHE=128
	# временные таблицы Percona в памяти, сверх этого на диск
	TUNE_TEMPTABLE=$((m / 16 / 64 * 64)); ((TUNE_TEMPTABLE < 128)) && TUNE_TEMPTABLE=128; ((TUNE_TEMPTABLE > 1024)) && TUNE_TEMPTABLE=1024
	return 0
}
