#!/bin/bash
# Вывод для программ (кабинет, мониторинг): одна строка JSON, ключи латиницей и постоянные,
# тексты для человека в них не попадают. Человеку то же показывают status, site list, backup list.
#   luckybx status --json
#   luckybx site list --json
#   luckybx backup list [ДОМЕН] --json

# api_num ЗНАЧЕНИЕ: число или null
api_num() { [[ "$1" =~ ^-?[0-9]+$ ]] && printf '%s' "$1" || printf 'null'; }
api_bool() { [[ "$1" == y ]] && printf 'true' || printf 'false'; }

# одна служба: {"id":..,"unit":..,"active":..,"enabled":..,"version":..}
api_svc() {
	local id="$1" unit="$2" ver="${3:-}" act=false en=false
	systemctl is-active -q "$unit" 2>/dev/null && act=true
	systemctl is-enabled -q "$unit" 2>/dev/null && en=true
	printf '{"id":%s,"unit":%s,"active":%s,"enabled":%s,"version":%s}' \
		"$(json_str "$id")" "$(json_str "$unit")" "$act" "$en" "$(json_str "$ver")"
}

# службы в том же составе, что в luckybx status
api_services() {
	local v out=()
	out+=("$(api_svc nginx nginx "$(nginx -v 2>&1 | grep -oE '[0-9.]+$')")")
	for v in $(php_versions_installed); do
		out+=("$(api_svc "php$v" "$(php_service "$v")" "$("$(php_bin "$v")" -r 'echo PHP_VERSION;' 2>/dev/null)")")
	done
	apache_installed && out+=("$(api_svc apache "$(apache_service)" "$(apachectl -v 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)")")
	out+=("$(api_svc db "$(db_service)" "$(db_cli -N -e 'select version()' 2>/dev/null)")")
	out+=("$(api_svc redis "$(os_redis_service)")")
	out+=("$(api_svc redis-cache redis-cache)")
	if [[ -f /etc/systemd/system/push-server@.service ]]; then
		out+=("$(api_svc push-sub push-server@sub-8010)")
		out+=("$(api_svc push-pub push-server@pub-9010)")
	fi
	systemctl is-enabled -q "$SPHINX_UNIT" 2>/dev/null && out+=("$(api_svc sphinx "$SPHINX_UNIT")")
	systemctl is-enabled -q opensearch 2>/dev/null && out+=("$(api_svc opensearch opensearch)")
	systemctl list-unit-files postfix.service >/dev/null 2>&1 && out+=("$(api_svc mail postfix)")
	out+=("$(api_svc cron "$(os_cron_service)")")
	local IFS=,
	printf '[%s]' "${out[*]}"
}

# дней до конца сертификата сайта или пусто
api_cert_days() {
	local f end
	f=$(site_get "$1" CERT)
	[[ -n "$f" && -f "$f" ]] || return 0
	end=$(openssl x509 -in "$f" -noout -enddate 2>/dev/null | cut -d= -f2)
	[[ -n "$end" ]] || return 0
	echo $(( ( $(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
}

# один сайт
api_site() {
	local d="$1" cron=n search=""
	[[ "$(site_opt_get "$d" cron)" == y ]] && cron=y
	search=$(site_search_engine "$d" 2>/dev/null)
	printf '{"domain":%s,"php":%s,"http":%s,"link":%s,"disabled":%s,"finished":%s,"https_redirect":%s,"cert":%s,"cert_days":%s,"cron":%s,"search":%s,"updates":%s}' \
		"$(json_str "$d")" "$(json_str "$(site_get "$d" PHP)")" "$(api_num "$(site_http_code "$d")")" \
		"$(json_str "$(site_link "$d")")" "$(api_bool "$(site_get "$d" DISABLED)")" \
		"$( [[ -n "$(site_get "$d" FINISHED)" ]] && echo true || echo false)" \
		"$(api_bool "$(site_get "$d" HTTPS_REDIRECT)")" "$(json_str "$(site_get "$d" CERT_TYPE)")" \
		"$(api_num "$(api_cert_days "$d")")" "$(api_bool "$cron")" "$(json_str "$search")" \
		"$(api_num "$(site_get "$d" UPDATES 0)")"
}

api_sites() {
	local d out=()
	for d in $(site_list); do out+=("$(api_site "$d")"); done
	local IFS=,
	printf '[%s]' "${out[*]}"
}

# шапка любого ответа: версия, имя сервера, время
api_head() {
	printf '"luckybx":%s,"host":%s,"time":%s' \
		"$(json_str "$LBX_VERSION")" "$(json_str "$(hostname -f 2>/dev/null || hostname)")" "$(json_str "$(date -Iseconds)")"
}

# luckybx status --json
api_status() {
	local mem disk load up
	mem=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^SwapTotal:/{st=$2} /^SwapFree:/{sf=$2}
		END{printf "{\"total_mb\":%d,\"available_mb\":%d,\"swap_total_mb\":%d,\"swap_used_mb\":%d}", t/1024, a/1024, st/1024, (st-sf)/1024}' /proc/meminfo)
	disk=$(df -Pk "$BX_HOME" 2>/dev/null | awk 'NR==2{gsub(/%/, "", $5); printf "{\"path\":\"%s\",\"total_mb\":%d,\"used_mb\":%d,\"free_mb\":%d,\"used_pct\":%d}", $6, $2/1024, $3/1024, $4/1024, $5}')
	load=$(awk '{printf "[%s,%s,%s]", $1, $2, $3}' /proc/loadavg)
	up=$(awk '{printf "%d", $1}' /proc/uptime)
	printf '{%s,"os":%s,"kernel":%s,"cpus":%s,"uptime":%s,"load":%s,"memory":%s,"disk":%s,"services":%s,"sites":%s}\n' \
		"$(api_head)" "$(json_str "$OS_NAME")" "$(json_str "$(uname -r)")" "$(cpu_n)" "$up" "$load" \
		"${mem:-null}" "${disk:-null}" "$(api_services)" "$(api_sites)"
}

# luckybx site list --json
api_site_list() { printf '{%s,"sites":%s}\n' "$(api_head)" "$(api_sites)"; }

# luckybx backup list [ДОМЕН] --json: копии на этом сервере; копии на другом сервере — backup offsite list
api_backup_list() {
	local d list id sz t out=() ids
	if [[ -n "${1:-}" ]]; then
		site_exists "$1" || { printf '{%s,"error":"no_site"}\n' "$(api_head)"; return 1; }
		list="$1"
	else
		list=$(site_list)
	fi
	for d in $list; do
		ids=()
		while read -r id; do
			[[ -n "$id" ]] || continue
			sz=$(du -sk "$(backup_dir "$d")/$id" 2>/dev/null | cut -f1)
			t=$(date -d "${id:0:8} ${id:9:2}:${id:11:2}:${id:13:2}" +%s 2>/dev/null)
			ids+=("$(printf '{"id":%s,"time":%s,"size_kb":%s,"safety":%s}' "$(json_str "$id")" "$(api_num "$t")" \
				"$(api_num "$sz")" "$([[ "$id" == *-before-* ]] && echo true || echo false)")")
		done < <(backup_list_ids "$d")
		local IFS=,
		out+=("$(printf '{"domain":%s,"backups":[%s]}' "$(json_str "$d")" "${ids[*]}")")
		unset IFS
	done
	local sched=false off=false IFS=,
	systemctl is-enabled -q luckybx-backup.timer 2>/dev/null && sched=true
	offsite_on && off=true
	printf '{%s,"schedule":%s,"offsite":%s,"sites":[%s]}\n' "$(api_head)" "$sched" "$off" "${out[*]}"
}
